#!/bin/bash
export BUILD_BRANCH="dev"

set -eo pipefail

# 配置参数
COMPATIBLE_MODE=true  # 启用兼容模式
DEFAULT_BRANCH="dev"  # 默认分支名称
DEFAULT_PROTOCOL_BRANCH="dev"  # 协议模块专用分支
WORKSPACE="./workspace"
SERVER_REPO="http://10.1.10.103:3800/project-server/server.git"
PROTOCOL_REPO="http://10.1.10.103:3800/project-server/protocol.git"

MAVEN_OPTS="-Dmaven.test.skip=true -Dmaven.compile.fork=true -T 1C"

# 输出带时间戳的信息
info() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] INFO: $*"
}

# 错误处理
error() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR: $*" >&2
    exit 1
}

# 检查依赖
check_dependencies() {
    command -v git >/dev/null 2>&1 || error "Git is not installed"
    command -v mvn >/dev/null 2>&1 || error "Maven is not installed"
}

# 初始化工作空间
init_workspace() {
    mkdir -p "${WORKSPACE}"
    cd "${WORKSPACE}" || error "Enter workspace failed"
}

# 增强版目录安全操作
safe_cd() {
    cd "$1" || error "进入目录失败: $1"
    info "当前工作目录: $(pwd)"
}

# 兼容性git操作
git_checkout_pull() {
    local repo_dir=$1
    local branch=$2
    
    if ${COMPATIBLE_MODE}; then
        safe_cd "${repo_dir}"
        git checkout "${branch}"
        git pull origin "${branch}"
        cd - > /dev/null
    else
        git -C "${repo_dir}" checkout "${branch}"
        git -C "${repo_dir}" pull origin "${branch}"
    fi
}



# 克隆/更新仓库
clone_or_update() {
    local repo_url=$1
    local target_dir=$2
    local branch=${3:-${DEFAULT_BRANCH}}

    if [[ -d "${target_dir}/.git" ]]; then
        info "更新仓库: ${target_dir} (分支: ${branch})"
        git_checkout_pull "${target_dir}" "${branch}"
    else
        info "克隆仓库: ${target_dir} (分支: ${branch})"
        git clone --branch "${branch}" "${repo_url}" "${target_dir}"
    fi
}

# Maven构建模块
build_module() {
    local module=$1
    info "Building module: ${module}"
    mvn ${MAVEN_OPTS} clean install || error "Build module ${module} failed"
}

main() {
    info "========== Start Build Process =========="
    check_dependencies
    init_workspace

    # 处理server仓库
    clone_or_update "${SERVER_REPO}" "server"

    # 处理protocol仓库（检出到server目录下）
    cd "server" || error "Enter server directory failed"
    clone_or_update "${PROTOCOL_REPO}" "protocol"

    # 构建protocol
    # cd "protocol" || error "Enter protocol directory failed"
    # build_module "protocol"
    # cd ..

    # 构建子模块
    for module in game login; do
        if [[ -d "${module}" ]]; then
            cd "${module}" || error "Enter ${module} directory failed"
            build_module "${module}"
            cd ..
        else
            error "Module directory ${module} not found"
        fi
    done

    info "========== Build Successful =========="
    info "Output artifacts:"
    find . -name '*.jar' -exec ls -lh {} \;
}

main "$@"
