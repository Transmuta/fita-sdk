<?php

declare(strict_types=1);

namespace FitaSh\Tracing;

/**
 * The commands of Redis and of the databases like it, in lowercase, as in `contract/driver_text.json`. A word that is in none
 * of these lists is not a command: it is what somebody sent.
 *
 * @internal
 */
final class Commands
{
    /** Those of Redis, Valkey and Memcached, and the names their clients give to an operation. */
    public const REDIS = 'acl add append asking auth batch bgrewriteaof bgsave bitcount bitfield bitfield_ro bitop bitpos blmove '
        . 'blmpop blpop brpop brpoplpush bzmpop bzpopmax bzpopmin cas client close cluster command commandlog '
        . 'config connect copy dbsize debug decr decrby del delete delex delifeq digest discard disconnect dump '
        . 'echo eval eval_ro evalsha evalsha_ro exec execute exists expire expireat expiretime failover fcall '
        . 'fcall_ro flush_all flushall flushdb function gat gats geoadd geodist geohash geopos georadius '
        . 'georadius_ro georadiusbymember georadiusbymember_ro geosearch geosearchstore get getbit getdel getex '
        . 'getrange gets getset hdel hello hexists hexpire hexpireat hexpiretime hget hgetall hgetdel hgetex '
        . 'hincrby hincrbyfloat hkeys hlen hmget hmset hotkeys hpersist hpexpire hpexpireat hpexpiretime hpttl '
        . 'hrandfield hscan hset hsetex hsetnx hstrlen httl hvals incr incrby incrbyfloat info keys lastsave '
        . 'latency lcs lindex linsert llen lmove lmpop lolwut lpop lpos lpush lpushx lrange lrem lset ltrim ma md '
        . 'me memory mg mget migrate mn module monitor move ms mset msetex msetnx multi object persist pexpire '
        . 'pexpireat pexpiretime pfadd pfcount pfdebug pfmerge pfselftest ping pipeline prepend psetex psubscribe '
        . 'psync pttl publish pubsub punsubscribe quit randomkey readonly readwrite rename renamenx replace '
        . 'replconf replicaof reset restore role rpop rpoplpush rpush rpushx sadd save scan scard script sdiff '
        . 'sdiffstore select set setbit setex setnx setrange shutdown sinter sintercard sinterstore sismember '
        . 'slaveof slowlog smembers smismember smove sort sort_ro spop spublish srandmember srem sscan ssubscribe '
        . 'stats strlen subscribe substr sunion sunionstore sunsubscribe swapdb sync time touch transaction ttl '
        . 'type unlink unsubscribe unwatch vadd vcard vdim vemb verbosity version vgetattr vinfo vismember vlinks '
        . 'vrandmember vrange vrem vsetattr vsim wait waitaof watch xack xackdel xadd xautoclaim xcfgset xclaim '
        . 'xdel xdelex xgroup xinfo xlen xpending xrange xread xreadgroup xrevrange xsetid xtrim zadd zcard zcount '
        . 'zdiff zdiffstore zincrby zinter zintercard zinterstore zlexcount zmpop zmscore zpopmax zpopmin '
        . 'zrandmember zrange zrangebylex zrangebyscore zrangestore zrank zrem zremrangebylex zremrangebyrank '
        . 'zremrangebyscore zrevrange zrevrangebylex zrevrangebyscore zrevrank zscan zscore zunion zunionstore';

    /** The Redis modules a command may be of: `JSON.SET`. */
    public const REDIS_MODULES = 'bf cf cms ft graph json tdigest topk ts vset';

    /** @var array<string, array<string, int>> */
    private static array $sets = [];

    public static function isRedis(string $word): bool
    {
        $parts = explode('.', strtolower($word), 2);

        return isset($parts[1])
            ? self::has(self::REDIS_MODULES, $parts[0]) && preg_match('/\A[a-z_]{1,20}\z/', $parts[1]) === 1
            : self::has(self::REDIS, $parts[0]);
    }

    private static function has(string $list, string $word): bool
    {
        self::$sets[$list] ??= array_flip(explode(' ', $list));

        return isset(self::$sets[$list][$word]);
    }
}
