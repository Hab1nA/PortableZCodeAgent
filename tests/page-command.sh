#!/bin/bash
# 页面测试用的 ttyd 子进程：输出固定文本、一个 OSC 52 剪贴板序列、一个 BEL。
printf '\033]0;PA-PAGE-TEST\007'
printf 'HELLO-PAGE-LINE-1\r\n'
printf 'HELLO-PAGE-LINE-2\r\n'
sleep 1
printf 'COPY-ME-123' | base64 | tr -d '\n' | {
    read -r b64
    printf '\033]52;c;%s\007' "$b64"
}
sleep 2
printf '\a'
sleep 300
