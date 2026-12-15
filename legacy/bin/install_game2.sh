rm -rf /server/game/2gameserver/cn
rm -rf /server/game/2gameserver/mapping

if [ "$LIB_CLEAR" = "1" ]; then
  rm -rf /server/game/2gameserver/lib/*
fi

unzip -oq /server/game/game.zip -d /server/game/2gameserver 
