rm -rf /server/game/gameserver/cn
rm -rf /server/game/gameserver/mapping

if [ "$LIB_CLEAR" = "1" ]; then
  rm -rf /server/game/gameserver/lib/*
fi

unzip -oq /server/game/game.zip -d /server/game/gameserver 
# cp /server/bin/game.sh /server/game/gameserver
