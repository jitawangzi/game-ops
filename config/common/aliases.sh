# ==============================================================================
# Linux 常用运维别名（由 bin/init-host.sh 安装到 ~/.bashrc，幂等加载）
# ==============================================================================

alias ll='ls -lh --color=auto'
alias lll='ls -lrt --time-style=full-iso --color=auto'
alias pss='ps -ef | grep -v grep | grep -i'
alias duu='du --max-depth=2 -h . | sort -h'

# 目录快速跳转
alias ops='cd /server/ops'
alias game='cd /server/game/gameserver'
alias gamelog='cd /server/game/gameserver/logs'
alias cross='cd /server/game/crossserver'
alias crosslog='cd /server/game/crossserver/logs'
alias login='cd /server/game/loginserver'
alias loginlog='cd /server/game/loginserver/logs'

# 常用运维命令缩写
alias sctl='/server/bin/serverctl.sh'
alias mwctl='/server/bin/middleware.sh'
alias srel='/server/bin/release.sh'

# less 高亮优化
export LESS_TERMCAP_so=$'\E[30;43m'
export LESS_TERMCAP_se=$'\E[0m'
