package sh.fita.tracing;

import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;

/**
 * The commands of the databases that have them, as in {@code contract/driver_text.json}, with the names their clients
 * give to an operation. What is not one of them is what somebody sent in its place, and does not leave the app.
 */
final class Commands {
    private Commands() {}

    /** The commands of MongoDB whose first field has the name of the collection: {@code {"find":"users"}}. */
    static final Set<String> ON_COLLECTION = words(
            "aggregate collmod collstats compact count create createindexes delete distinct drop dropindexes find "
            + "findandmodify insert listindexes mapreduce reindex update validate");
    /** All of MongoDB's. */
    static final Set<String> MONGODB = words(String.join(" ", ON_COLLECTION) + " "
            + "aborttransaction authenticate buildinfo bulkwrite committransaction connectionstatus countdocuments "
            + "createcollection createindex createuser currentop dbstats deletemany deleteone dropcollection dropdatabase "
            + "dropindex endsessions estimateddocumentcount explain findone findoneanddelete findoneandreplace "
            + "findoneandupdate getmore getparameter hello hostinfo insertmany insertone ismaster killcursors killop "
            + "listcollections listdatabases ping remove renamecollection replaceone runcommand rungetmore saslcontinue "
            + "saslstart save serverstatus startsession updatemany updateone usersinfo watch");
    /** Those of Redis, Valkey and Memcached. */
    static final Set<String> REDIS = words(
            "acl add append asking auth batch bgrewriteaof bgsave bitcount bitfield bitfield_ro bitop bitpos blmove blmpop "
            + "blpop brpop brpoplpush bzmpop bzpopmax bzpopmin cas client close cluster command commandlog config connect "
            + "copy dbsize debug decr decrby del delete delex delifeq digest discard disconnect dump echo eval eval_ro "
            + "evalsha evalsha_ro exec execute exists expire expireat expiretime failover fcall fcall_ro flush_all flushall "
            + "flushdb function gat gats geoadd geodist geohash geopos georadius georadius_ro georadiusbymember "
            + "georadiusbymember_ro geosearch geosearchstore get getbit getdel getex getrange gets getset hdel hello hexists "
            + "hexpire hexpireat hexpiretime hget hgetall hgetdel hgetex hincrby hincrbyfloat hkeys hlen hmget hmset hotkeys "
            + "hpersist hpexpire hpexpireat hpexpiretime hpttl hrandfield hscan hset hsetex hsetnx hstrlen httl hvals incr "
            + "incrby incrbyfloat info keys lastsave latency lcs lindex linsert llen lmove lmpop lolwut lpop lpos lpush "
            + "lpushx lrange lrem lset ltrim ma md me memory mg mget migrate mn module monitor move ms mset msetex msetnx "
            + "multi object persist pexpire pexpireat pexpiretime pfadd pfcount pfdebug pfmerge pfselftest ping pipeline "
            + "prepend psetex psubscribe psync pttl publish pubsub punsubscribe quit randomkey readonly readwrite rename "
            + "renamenx replace replconf replicaof reset restore role rpop rpoplpush rpush rpushx sadd save scan scard script "
            + "sdiff sdiffstore select set setbit setex setnx setrange shutdown sinter sintercard sinterstore sismember "
            + "slaveof slowlog smembers smismember smove sort sort_ro spop spublish srandmember srem sscan ssubscribe stats "
            + "strlen subscribe substr sunion sunionstore sunsubscribe swapdb sync time touch transaction ttl type unlink "
            + "unsubscribe unwatch vadd vcard vdim vemb verbosity version vgetattr vinfo vismember vlinks vrandmember vrange "
            + "vrem vsetattr vsim wait waitaof watch xack xackdel xadd xautoclaim xcfgset xclaim xdel xdelex xgroup xinfo "
            + "xlen xpending xrange xread xreadgroup xrevrange xsetid xtrim zadd zcard zcount zdiff zdiffstore zincrby zinter "
            + "zintercard zinterstore zlexcount zmpop zmscore zpopmax zpopmin zrandmember zrange zrangebylex zrangebyscore "
            + "zrangestore zrank zrem zremrangebylex zremrangebyrank zremrangebyscore zrevrange zrevrangebylex "
            + "zrevrangebyscore zrevrank zscan zscore zunion zunionstore");
    /** The modules of Redis, whose commands have a dot: {@code JSON.SET}. */
    static final Set<String> REDIS_MODULES = words("bf cf cms ft graph json tdigest topk ts vset");

    // how long the command of a module is, after the dot
    private static final int OF_MODULE = 20;

    static boolean isMongodb(String word) {
        return MONGODB.contains(word.toLowerCase(Locale.ROOT));
    }

    static boolean isRedis(String word) {
        String command = word.toLowerCase(Locale.ROOT);
        if (REDIS.contains(command)) return true;
        int dot = command.indexOf('.');
        if (dot < 0 || !REDIS_MODULES.contains(command.substring(0, dot))) return false;
        int length = command.length() - dot - 1;
        if (length < 1 || length > OF_MODULE) return false;
        for (int i = dot + 1; i < command.length(); i++) {
            char c = command.charAt(i);
            if ((c < 'a' || c > 'z') && c != '_') return false;
        }
        return true;
    }

    private static Set<String> words(String text) {
        return new HashSet<>(List.of(text.split(" ")));
    }
}
