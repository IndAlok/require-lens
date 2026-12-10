"""Run a child in a bounded Windows 10+ job using documented Win32 APIs."""
import ctypes as C
from ctypes import wintypes as W
from contextlib import ExitStack
import msvcrt
import os
import subprocess
import time


class JobError(ValueError):
    pass


class BasicLimits(C.Structure):
    _fields_ = [
        ("ProcessTime", C.c_longlong), ("JobTime", C.c_longlong), ("LimitFlags", W.DWORD),
        ("MinimumWorkingSet", C.c_size_t), ("MaximumWorkingSet", C.c_size_t),
        ("ActiveProcessLimit", W.DWORD), ("Affinity", C.c_size_t),
        ("PriorityClass", W.DWORD), ("SchedulingClass", W.DWORD),
    ]


class ExtendedLimits(C.Structure):
    _fields_ = [
        ("Basic", BasicLimits), ("IoCounters", C.c_ulonglong * 6),
        ("ProcessMemoryLimit", C.c_size_t), ("JobMemoryLimit", C.c_size_t),
        ("PeakProcessMemory", C.c_size_t), ("PeakJobMemory", C.c_size_t),
    ]


class StartupInfo(C.Structure):
    _fields_ = [
        ("cb", W.DWORD), ("reserved", W.LPWSTR), ("desktop", W.LPWSTR), ("title", W.LPWSTR),
        ("x", W.DWORD), ("y", W.DWORD), ("x_size", W.DWORD), ("y_size", W.DWORD),
        ("x_chars", W.DWORD), ("y_chars", W.DWORD), ("fill", W.DWORD), ("flags", W.DWORD),
        ("show", W.WORD), ("reserved_size", W.WORD), ("reserved_data", C.c_void_p),
        ("stdin", W.HANDLE), ("stdout", W.HANDLE), ("stderr", W.HANDLE),
    ]


class StartupInfoEx(C.Structure):
    _fields_ = [("info", StartupInfo), ("attributes", C.c_void_p)]


class ProcessInfo(C.Structure):
    _fields_ = [("process", W.HANDLE), ("thread", W.HANDLE), ("pid", W.DWORD), ("tid", W.DWORD)]


def win_error(operation):
    return JobError("%s failed (Windows error %d)" % (operation, C.get_last_error()))


def checked(value, operation):
    if not value:
        raise win_error(operation)
    return value


def kernel_api():
    k = C.WinDLL("kernel32", use_last_error=True)
    ptr, size, h, dw, b = C.c_void_p, C.c_size_t, W.HANDLE, W.DWORD, W.BOOL

    def bind(name, result, *args):
        fn = getattr(k, name)
        fn.argtypes, fn.restype = args, result

    bind("CreateJobObjectW", h, ptr, W.LPCWSTR)
    bind("SetInformationJobObject", b, h, C.c_int, ptr, dw)
    bind("InitializeProcThreadAttributeList", b, ptr, dw, dw, C.POINTER(size))
    bind("UpdateProcThreadAttribute", b, ptr, dw, size, ptr, size, ptr, ptr)
    bind("DeleteProcThreadAttributeList", None, ptr)
    bind("CreateProcessW", b, W.LPCWSTR, W.LPWSTR, ptr, ptr, b, dw, ptr, W.LPCWSTR,
         C.POINTER(StartupInfoEx), C.POINTER(ProcessInfo))
    bind("IsProcessInJob", b, h, h, C.POINTER(b))
    bind("ResumeThread", dw, h)
    bind("TerminateJobObject", b, h, W.UINT)
    bind("WaitForSingleObject", dw, h, dw)
    bind("GetExitCodeProcess", b, h, C.POINTER(dw))
    bind("PeekNamedPipe", b, h, ptr, dw, ptr, C.POINTER(dw), ptr)
    bind("CloseHandle", b, h)
    return k


JOB_EXTENDED_LIMITS = 9
PROCESS_MEMORY, JOB_MEMORY, KILL_ON_CLOSE = 0x100, 0x200, 0x2000
HANDLE_LIST, JOB_LIST = 0x20002, 0x2000D
CREATE_SUSPENDED, NEW_PROCESS_GROUP = 0x4, 0x200
UNICODE_ENVIRONMENT, EXTENDED_STARTUP = 0x400, 0x80000
USE_STD_HANDLES = 0x100
WAIT_TIMEOUT, WAIT_FAILED = 258, 0xFFFFFFFF


def create_suspended(k, job, command, env, fds, resources):
    size = C.c_size_t()
    k.InitializeProcThreadAttributeList(None, 2, 0, C.byref(size))
    if not size.value:
        raise win_error("sizing process attributes")
    attributes = C.create_string_buffer(size.value)
    checked(k.InitializeProcThreadAttributeList(attributes, 2, 0, C.byref(size)), "process attributes")
    try:
        handles = (W.HANDLE * 3)(*(msvcrt.get_osfhandle(fd) for fd in fds))
        jobs = (W.HANDLE * 1)(job)
        for key, values in ((HANDLE_LIST, handles), (JOB_LIST, jobs)):
            checked(k.UpdateProcThreadAttribute(attributes, 0, key, values, C.sizeof(values), None, None),
                    "process handle/job attributes")
        startup = StartupInfoEx()
        startup.info.cb = C.sizeof(startup)
        startup.info.flags = USE_STD_HANDLES
        startup.info.stdin, startup.info.stdout, startup.info.stderr = handles
        startup.attributes = C.cast(attributes, C.c_void_p)
        info = ProcessInfo()
        cmdline = C.create_unicode_buffer(subprocess.list2cmdline(command))
        environment = C.create_unicode_buffer("\0".join(
            key + "=" + env[key] for key in sorted(env, key=str.upper)) + "\0")
        flags = CREATE_SUSPENDED | NEW_PROCESS_GROUP | UNICODE_ENVIRONMENT | EXTENDED_STARTUP
        # JOB_LIST enrolls the process at creation; there is no unassigned running child.
        checked(k.CreateProcessW(command[0], cmdline, None, None, True, flags, environment, None,
                                 C.byref(startup), C.byref(info)), "creating supervised process")
        resources.callback(k.CloseHandle, info.process)
        resources.callback(k.CloseHandle, info.thread)
        assigned = W.BOOL()
        checked(k.IsProcessInJob(info.process, job, C.byref(assigned)), "checking job membership")
        if not assigned.value:
            raise JobError("process was not assigned to the supervisor job")
        if k.ResumeThread(info.thread) == 0xFFFFFFFF:
            raise win_error("starting supervised process")
        return info.process
    finally:
        k.DeleteProcThreadAttributeList(attributes)


def read_ready(k, fd):
    available = W.DWORD()
    if not k.PeekNamedPipe(msvcrt.get_osfhandle(fd), None, 0, None, C.byref(available), None):
        if C.get_last_error() in (109, 233):  # Broken or disconnected pipe.
            return b""
        raise win_error("reading supervised output")
    if not available.value:
        return None
    return os.read(fd, min(32768, available.value))


def run(command, env, timeout, stdout_limit, memory_mib):
    k = kernel_api()
    deadline = time.monotonic() + timeout
    with ExitStack() as resources:
        job = checked(k.CreateJobObjectW(None, None), "creating supervisor job")
        resources.callback(k.CloseHandle, job)
        limits = ExtendedLimits()
        limits.Basic.LimitFlags = KILL_ON_CLOSE | JOB_MEMORY | PROCESS_MEMORY
        limits.ProcessMemoryLimit = limits.JobMemoryLimit = memory_mib * 1024**2
        checked(k.SetInformationJobObject(job, JOB_EXTENDED_LIMITS, C.byref(limits), C.sizeof(limits)),
                "setting job resource limits")
        with ExitStack() as child_handles:
            child_input = os.open(os.devnull, os.O_RDONLY | os.O_BINARY)
            child_handles.callback(os.close, child_input)
            reads, writes = [], []
            for _ in range(2):
                reader, writer = os.pipe()
                resources.callback(os.close, reader)
                child_handles.callback(os.close, writer)
                reads.append(reader)
                writes.append(writer)
            for fd in (child_input, *writes):
                os.set_inheritable(fd, True)
            process = create_suspended(k, job, command, env, [child_input, *writes], resources)

        active, out, sizes = {0, 1}, bytearray(), [0, 0]
        status = None
        while active or status is None:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise JobError("operation exceeded its time limit")
            progressed = False
            for index in tuple(active):
                chunk = read_ready(k, reads[index])
                if chunk is None:
                    continue
                progressed = True
                if not chunk:
                    active.remove(index)
                    continue
                sizes[index] += len(chunk)
                if sizes[index] > (stdout_limit if index == 0 else 65536):
                    raise JobError("operation exceeded its output limit")
                if index == 0:
                    out.extend(chunk)
            delay = 0 if progressed else max(1, min(10, int(1000 * remaining)))
            if status is None:
                wait = k.WaitForSingleObject(process, delay)
                if wait == WAIT_FAILED:
                    raise win_error("waiting for supervised process")
                if wait not in (0, WAIT_TIMEOUT):
                    raise JobError("unexpected process wait status")
                if wait == 0:
                    code = W.DWORD()
                    checked(k.GetExitCodeProcess(process, C.byref(code)), "reading process status")
                    status = code.value
                    checked(k.TerminateJobObject(job, 1), "stopping remaining job processes")
            elif not progressed and active:
                time.sleep(delay / 1000)
        return status, bytes(out)
