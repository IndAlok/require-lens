.text
.globl luaopen_demo
.hidden luaopen_demo
.type luaopen_demo,@function
luaopen_demo:
  xor %eax, %eax
  ret
.size luaopen_demo, .-luaopen_demo
