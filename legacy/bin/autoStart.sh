#!bin/bash
. /etc/profile
. ~/.bash_profile

#mysql-router
cd /server/mysql-router/mysql-router-8.0.26-linux-glibc2.12-x86_64/server/

rm -rf /server/mysql-router/mysql-router-8.0.26-linux-glibc2.12-x86_64/server/mysqlrouter.pid
sh /server/mysql-router/mysql-router-8.0.26-linux-glibc2.12-x86_64/server/start.sh

#redis
/server/redis/bin/redis-server /server/redis/etc/redis.conf

#nginx
/server/nginx/sbin/nginx

#apollo 
cd /server/apollo/configservice/scripts
sh /server/apollo/configservice/scripts/startup.sh

cd /server/apollo/adminservice/scripts
sh /server/apollo/adminservice/scripts/startup.sh

cd /server/apollo/portal/scripts
sh /server/apollo/portal/scripts/startup.sh

#zk
sh /server/zookeeper/zookeeper1/bin/zkServer.sh start /server/zookeeper/zookeeper1/conf/zoo.cfg

sh /server/zookeeper/zookeeper2/bin/zkServer.sh start /server/zookeeper/zookeeper2/conf/zoo.cfg

sh /server/zookeeper/zookeeper3/bin/zkServer.sh start /server/zookeeper/zookeeper3/conf/zoo.cfg

#shardingsphere
sh /server/shardingsphere/shardingsphere1/bin/start.sh 3340

sh /server/shardingsphere/shardingsphere2/bin/start.sh 3341

sh /server/shardingsphere/shardingsphere3/bin/start.sh 3342


#zkui
cd /server/zookeeper/zkui
sh /server/zookeeper/zkui/run.sh


#game
cd /server/game/loginserver
sh /server/game/loginserver/login.sh start

cd /server/game/crossserver
sh /server/game/crossserver/cross.sh start

cd /server/game/gameserver
sh /server/game/gameserver/game.sh start

cd /server/game/gameserver2
sh /server/game/gameserver2/game.sh start

cd /server/game/gmserver
sh /server/game/gmserver/run.sh start

#rocketmq
cd /server/rocketmq/rocketmq-all-4.9.2/distribution/target/rocketmq-4.9.2/rocketmq-4.9.2

nohup sh ./bin/mqnamesrv &
nohup sh ./bin/mqbroker -n localhost:9876 &

sh /server/tomcat/bin/startup.sh

# npc
nohup /server/nps2/npc -config=/server/nps2/conf/npc.conf &

#
nohup /server/monitor/mysqld_exporter-0.12.1.linux-amd64/mysqld_exporter --config.my-cnf=/server/monitor/mysqld_exporter-0.12.1.linux-amd64/my.cnf &
