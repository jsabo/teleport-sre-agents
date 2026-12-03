# HolmesGPT caps each shell command at 800 MB of virtual memory by default;
# tsh, a Go program, reserves more than that when it starts.
export TOOL_MEMORY_LIMIT_MB=2048
