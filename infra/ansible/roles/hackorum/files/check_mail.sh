#!/bin/bash
# mailserver healthcheck: smtp listens, and rspamd answers the way postfix asks it (milter option negotiation)
ss -lnt | grep -q ':25 ' || exit 1
exec 3<>/dev/tcp/127.0.0.1/11332 || exit 1
printf '\0\0\0\15O\0\0\0\6\0\0\1\377\0\37\377\377' >&3
[ "$(timeout 3 head -c 5 <&3 | tail -c 1)" = O ]
