# frozen_string_literal: true

module Fita
  module Tracing
    # The commands of the databases that have them (`contract/driver_text.json`), in small letters. A word that is in none of
    # the lists is what somebody sent, and `QueryText` doesn't let it out.
    module Commands
      # Of MongoDB, the ones whose first field has the name of the collection: `{"find":"users"}`.
      ON_COLLECTION = <<~NAMES.split.to_h { |name| [name, true] }.freeze
        aggregate collmod collstats compact count create createindexes delete distinct drop dropindexes find
        findandmodify insert listindexes mapreduce reindex update validate
      NAMES
      # The commands of MongoDB, and the names its drivers give to an operation.
      MONGO = <<~NAMES.split.to_h { |name| [name, true] }.merge(ON_COLLECTION).freeze
        aborttransaction authenticate buildinfo bulkwrite committransaction connectionstatus countdocuments
        createcollection createindex createuser currentop dbstats deletemany deleteone dropcollection
        dropdatabase dropindex endsessions estimateddocumentcount explain findone findoneanddelete
        findoneandreplace findoneandupdate getmore getparameter hello hostinfo insertmany insertone ismaster
        killcursors killop listcollections listdatabases ping remove renamecollection replaceone runcommand
        rungetmore saslcontinue saslstart save serverstatus startsession updatemany updateone usersinfo watch
      NAMES
      # The commands of Redis, Valkey and Memcached, and the names their clients give to an operation.
      REDIS = <<~NAMES.split.to_h { |name| [name, true] }.freeze
        acl add append asking auth batch bgrewriteaof bgsave bitcount bitfield bitfield_ro bitop bitpos blmove
        blmpop blpop brpop brpoplpush bzmpop bzpopmax bzpopmin cas client close cluster command commandlog
        config connect copy dbsize debug decr decrby del delete delex delifeq digest discard disconnect dump
        echo eval eval_ro evalsha evalsha_ro exec execute exists expire expireat expiretime failover fcall
        fcall_ro flush_all flushall flushdb function gat gats geoadd geodist geohash geopos georadius
        georadius_ro georadiusbymember georadiusbymember_ro geosearch geosearchstore get getbit getdel getex
        getrange gets getset hdel hello hexists hexpire hexpireat hexpiretime hget hgetall hgetdel hgetex
        hincrby hincrbyfloat hkeys hlen hmget hmset hotkeys hpersist hpexpire hpexpireat hpexpiretime hpttl
        hrandfield hscan hset hsetex hsetnx hstrlen httl hvals incr incrby incrbyfloat info keys lastsave
        latency lcs lindex linsert llen lmove lmpop lolwut lpop lpos lpush lpushx lrange lrem lset ltrim ma md
        me memory mg mget migrate mn module monitor move ms mset msetex msetnx multi object persist pexpire
        pexpireat pexpiretime pfadd pfcount pfdebug pfmerge pfselftest ping pipeline prepend psetex psubscribe
        psync pttl publish pubsub punsubscribe quit randomkey readonly readwrite rename renamenx replace
        replconf replicaof reset restore role rpop rpoplpush rpush rpushx sadd save scan scard script sdiff
        sdiffstore select set setbit setex setnx setrange shutdown sinter sintercard sinterstore sismember
        slaveof slowlog smembers smismember smove sort sort_ro spop spublish srandmember srem sscan ssubscribe
        stats strlen subscribe substr sunion sunionstore sunsubscribe swapdb sync time touch transaction ttl
        type unlink unsubscribe unwatch vadd vcard vdim vemb verbosity version vgetattr vinfo vismember vlinks
        vrandmember vrange vrem vsetattr vsim wait waitaof watch xack xackdel xadd xautoclaim xcfgset xclaim
        xdel xdelex xgroup xinfo xlen xpending xrange xread xreadgroup xrevrange xsetid xtrim zadd zcard zcount
        zdiff zdiffstore zincrby zinter zintercard zinterstore zlexcount zmpop zmscore zpopmax zpopmin
        zrandmember zrange zrangebylex zrangebyscore zrangestore zrank zrem zremrangebylex zremrangebyrank
        zremrangebyscore zrevrange zrevrangebylex zrevrangebyscore zrevrank zscan zscore zunion zunionstore
      NAMES
      # The modules of Redis, which have commands of their own: `JSON.SET`.
      MODULES = %w[bf cf cms ft graph json tdigest topk ts vset].freeze
      OF_MODULE = /\A(?:#{MODULES.join("|")})\.[a-z_]{1,20}\z/

      module_function

      def redis?(word) = REDIS.key?(word.downcase) || OF_MODULE.match?(word.downcase)
      def mongo?(word) = MONGO.key?(word.downcase)
      def on_collection?(word) = ON_COLLECTION.key?(word.downcase)
    end
  end
end
