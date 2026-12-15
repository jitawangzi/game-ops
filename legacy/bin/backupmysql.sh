#!bin/bash
cd /game/game/mysqlbackup
echo "You are in backup dir"
mv backup* old
echo "Old dbs are moved to oldbackup folder"
Date=`date "+%Y-%m-%d--%H:%M:%S"`
File=backup-$Date
#/game/mysql80/bin/mysqldump -S /tmp/mysql80.sock -uroot -ppassword --all-databases | gzip > $File.sql.gz
#免密码
/game/mysql80/bin/mysqlpump --login-path=liao --socket /tmp/mysql80.sock --all-databases | gzip > $File.sql.gz 
echo "Your database backup successfully completed"
