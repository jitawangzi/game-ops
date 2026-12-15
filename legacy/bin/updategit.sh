. /etc/profile
. ~/.bash_profile

#更新git
cd /server/game/git/src
git pull

cd /server/game/git2/src
git pull


#同步到程序目录,忽略一样的文件

rsync -r --checksum /server/game/git/src/First_party/program/tools/Server/output/xml/data/ /server/game/gameserver/xml
rsync -r --checksum /server/game/git2/src/First_party/program/tools/Server/output/xml/data/ /server/game/qa_gameserver/xml


#rsync -r --checksum /server/game/git_flower/src/First_party/program/tools/Server/output/xml/data/ /server/game/gameserver_flower/xml


