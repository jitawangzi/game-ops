#!/bin/bash

#sh /server/bin/updategit.sh

/server/app/nexus/nexus-3.78.1-02/bin/nexus start

# mysql
nohup /server/mysql/bin/mysqld_safe --defaults-file=/server/mysql/my.cnf --ledir=/server/mysql/bin --user=mysql  &

# apollo
sh /server/apollo/configservice/scripts/startup.sh 
sh /server/apollo/adminservice/scripts/startup.sh 
sh /server/apollo/portalservice/scripts/startup.sh 

# zookeeper
sh /server/zookeeper/zookeeper1/bin/zkServer.sh start /server/zookeeper/zookeeper1/conf/zoo.cfg
sh /server/zookeeper/zookeeper2/bin/zkServer.sh start /server/zookeeper/zookeeper2/conf/zoo.cfg
sh /server/zookeeper/zookeeper3/bin/zkServer.sh start /server/zookeeper/zookeeper3/conf/zoo.cfg

# zkui
cd /server/zookeeper/zkui
sh /server/zookeeper/zkui/run.sh 

# redis 集群
/server/redis/redis1/bin/redis-server /server/redis/redis1/etc/redis.conf 
/server/redis/redis2/bin/redis-server /server/redis/redis2/etc/redis.conf 
/server/redis/redis3/bin/redis-server /server/redis/redis3/etc/redis.conf 
/server/redis/redis4/bin/redis-server /server/redis/redis4/etc/redis.conf 
/server/redis/redis5/bin/redis-server /server/redis/redis5/etc/redis.conf
/server/redis/redis6/bin/redis-server /server/redis/redis6/etc/redis.conf

# login
cd /server/game/loginserver
sh /server/game/loginserver/login.sh start

# game
cd /server/game/gameserver
sh /server/game/gameserver/game.sh start

# cross
cd /server/game/crossserver
sh /server/game/crossserver/cross.sh start


