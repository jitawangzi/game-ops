#!/bin/bash

# 设置服务器类型
export SERVER_TYPE="loginserver"

# 引入通用函数库和配置
source "/server/bin/load_config.sh" || exit 1
PID_FILE="${ServerName}.pid"
LOG_FILE="$SERVER_NOHUP_ERR"


# Server Name
ServerName="LoginServer"


#jvm arguments
JVM_ARGS="-XX:+HeapDumpOnOutOfMemoryError -XX:HeapDumpPath=oom.dump
-Xmx8g
-Xms1g
-Xss256k
-XX:MaxDirectMemorySize=2g
-XX:+UseG1GC 
-XX:+UseCompressedOops 
-XX:+UseCompressedClassPointers
-verbose:gc
-XX:+PrintCommandLineFlags
-XX:+ExplicitGCInvokesConcurrent
-Djava.security.egd=file:/dev/./urandom
-Xlog:gc*,safepoint:logs/gc/gc.log:time,uptime:filecount=100,filesize=50M
--add-opens java.base/java.lang=ALL-UNNAMED --add-opens java.base/java.util=ALL-UNNAMED -Dio.netty.tryReflectionSetAccessible=true
"


DEBUG="-agentlib:jdwp=transport=dt_socket,address=*:8390,server=y,suspend=n"

APP_CLASSPATH="-cp .:./lib/*:../lib/*"
PROPERTY="-Djava.library.path=/usr/local/lib -Djdk.attach.allowAttachSelf=true"
#注意端口
JPROFILER="-agentpath:/server/jprofiler14.0.3/bin/linux-x64/libjprofilerti.so=port=8013,nowait,address=0.0.0.0"
APOLLO_ARGS="-Dapp.id=login -Denv=dev -Dapollo.cluster=default -Dapollo.meta=http://"$APOLLO_HOST":"$APOLLO_PORT""
LOG_PATH="-DSEVER_PATH=."
#OTHER_ARGS="-Dserver.run.mode=test"

#main class
MAIN_CLASS="cn.game.login.LoginServer"
APP_ARGS="xy_login_1"


source "/server/bin/common_server.sh"

