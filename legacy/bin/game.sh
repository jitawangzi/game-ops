#!/bin/bash

# 设置服务器类型
export SERVER_TYPE="gameserver"

# 引入通用函数库和配置
source "/server/bin/load_config.sh" || exit 1

# Server配置
ServerName="GameServer"
MAIN_CLASS="cn.game.games.net.game.GameServer"

PID_FILE="${ServerName}.pid"
LOG_FILE="$SERVER_NOHUP_ERR"


#jvm arguments

JVM_ARGS="-XX:+HeapDumpOnOutOfMemoryError -XX:HeapDumpPath=oom.dump
-Xmx10g
-Xms1g
-Xss256k
-XX:MaxDirectMemorySize=4g
-XX:+UseG1GC 
-XX:+UseCompressedOops 
-XX:+UseCompressedClassPointers
-XX:+SegmentedCodeCache 
-verbose:gc
-XX:+PrintCommandLineFlags
-XX:+ExplicitGCInvokesConcurrent
-Djava.security.egd=file:/dev/./urandom
-Dcom.sun.management.jmxremote
-Dcom.sun.management.jmxremote.port=8012
-Dcom.sun.management.jmxremote.rmi.port=8012
-Dcom.sun.management.jmxremote.authenticate=false
-Dcom.sun.management.jmxremote.ssl=false
-Djava.rmi.server.hostname=42.192.58.23
-XX:NativeMemoryTracking=summary
-Xlog:gc*,safepoint:logs/gc/gc.log:time,uptime:filecount=100,filesize=100M
--add-opens java.base/java.lang=ALL-UNNAMED
--add-opens java.base/java.util=ALL-UNNAMED -Dio.netty.tryReflectionSetAccessible=true"

DEBUG="-agentlib:jdwp=transport=dt_socket,address=*:8011,server=y,suspend=n"
JPROFILER="-agentpath:/server/jprofiler14.0.3/bin/linux-x64/libjprofilerti.so=port=8013,nowait,address=0.0.0.0"

APP_CLASSPATH="-cp .:./resources:./lib/*:../lib/*"
PROPERTY="-Djava.library.path=/usr/local/lib -Djdk.attach.allowAttachSelf=true"
APOLLO_ARGS="-Dapp.id=game -Denv=dev -Dapollo.cluster=default -Dapollo.meta=http://"$APOLLO_HOST":"$APOLLO_PORT""
#RUN_MODULE="-Dserver.run.mode=PRESSURE -DpressureDev=true -DrandomPlayerServer=false -DDisableRecharge=true"
#RUN_MODULE="-Dserver.run.mode=test -DDisableRecharge=false"
OTHER_ARGS="-DSEVER_PATH=.. -DrecordMessageLength=false"

#application arguments
#APP_ARGS="resources/applicationContext-dataserver.xml resources/applicationContext-gameserver.xml"
APP_ARGS="xy_game_1"

source "/server/bin/common_server.sh"

