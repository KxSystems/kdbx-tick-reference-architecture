g:hopen 5013;
g ".kxgw.reconnect[]";
r:g(`.kxgw.query;`rdb;"count energy");
if[-7h<>type r; -2 "RDB query failed during readiness";exit 1];
hclose g;
exit 0;
