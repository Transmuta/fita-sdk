using System;
using System.Collections.Frozen;

namespace FitaSh.Tracing;

/// <summary>The commands of the databases that have them, as in <c>contract/driver_text.json</c>, with the names their
/// clients give to an operation. What is not one of them is what somebody sent in its place, and does not leave the
/// app.</summary>
internal static class Commands
{
    /// <summary>The commands of MongoDB whose first field has the name of the collection:
    /// <c>{"find":"users"}</c>.</summary>
    public static readonly FrozenSet<string> OnCollection = Words(
        "aggregate collmod collstats compact count create createindexes delete distinct drop dropindexes find "
        + "findandmodify insert listindexes mapreduce reindex update validate");

    /// <summary>All of MongoDB's.</summary>
    public static readonly FrozenSet<string> Mongodb = Words(string.Join(' ', OnCollection) + " "
        + "aborttransaction authenticate buildinfo bulkwrite committransaction connectionstatus countdocuments "
        + "createcollection createindex createuser currentop dbstats deletemany deleteone dropcollection dropdatabase "
        + "dropindex endsessions estimateddocumentcount explain findone findoneanddelete findoneandreplace "
        + "findoneandupdate getmore getparameter hello hostinfo insertmany insertone ismaster killcursors killop "
        + "listcollections listdatabases ping remove renamecollection replaceone runcommand rungetmore saslcontinue "
        + "saslstart save serverstatus startsession updatemany updateone usersinfo watch");

    /// <summary>Those of Redis, Valkey and Memcached.</summary>
    public static readonly FrozenSet<string> Redis = Words(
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

    /// <summary>The modules of Redis, whose commands have a dot: <c>JSON.SET</c>.</summary>
    public static readonly FrozenSet<string> RedisModules = Words("bf cf cms ft graph json tdigest topk ts vset");

    // how long the command of a module is, after the dot
    private const int OfModule = 20;

    public static bool IsMongodb(string word) => Mongodb.Contains(word.ToLowerInvariant());

    public static bool IsRedis(string word)
    {
        var command = word.ToLowerInvariant();
        if (Redis.Contains(command)) return true;
        var dot = command.IndexOf('.');
        return dot >= 0 && RedisModules.Contains(command[..dot]) && command.Length - dot - 1 is >= 1 and <= OfModule
            && command.AsSpan(dot + 1).IndexOfAnyExcept(Letters) < 0;
    }

    private static readonly System.Buffers.SearchValues<char> Letters = System.Buffers.SearchValues.Create("abcdefghijklmnopqrstuvwxyz_");

    private static FrozenSet<string> Words(string text) => text.Split(' ').ToFrozenSet(StringComparer.Ordinal);
}
