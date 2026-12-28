defmodule FitaSh.Tracing.Commands do
  @moduledoc """
  The commands of the databases that have no SQL. What isn't one, in the place of a command, is what somebody sent. The
  lists are the ones of `contract/driver_text.json`, and a test compares them.
  """

  # Redis, Valkey and Memcached, and the names their clients give to an operation
  @redis MapSet.new(~w(
    acl add append asking auth batch bgrewriteaof bgsave bitcount bitfield bitfield_ro bitop bitpos blmove
    blmpop blpop brpop brpoplpush bzmpop bzpopmax bzpopmin cas client close cluster command commandlog config
    connect copy dbsize debug decr decrby del delete delex delifeq digest discard disconnect dump echo eval
    eval_ro evalsha evalsha_ro exec execute exists expire expireat expiretime failover fcall fcall_ro
    flush_all flushall flushdb function gat gats geoadd geodist geohash geopos georadius georadius_ro
    georadiusbymember georadiusbymember_ro geosearch geosearchstore get getbit getdel getex getrange gets
    getset hdel hello hexists hexpire hexpireat hexpiretime hget hgetall hgetdel hgetex hincrby hincrbyfloat
    hkeys hlen hmget hmset hotkeys hpersist hpexpire hpexpireat hpexpiretime hpttl hrandfield hscan hset
    hsetex hsetnx hstrlen httl hvals incr incrby incrbyfloat info keys lastsave latency lcs lindex linsert
    llen lmove lmpop lolwut lpop lpos lpush lpushx lrange lrem lset ltrim ma md me memory mg mget migrate mn
    module monitor move ms mset msetex msetnx multi object persist pexpire pexpireat pexpiretime pfadd pfcount
    pfdebug pfmerge pfselftest ping pipeline prepend psetex psubscribe psync pttl publish pubsub punsubscribe
    quit randomkey readonly readwrite rename renamenx replace replconf replicaof reset restore role rpop
    rpoplpush rpush rpushx sadd save scan scard script sdiff sdiffstore select set setbit setex setnx setrange
    shutdown sinter sintercard sinterstore sismember slaveof slowlog smembers smismember smove sort sort_ro
    spop spublish srandmember srem sscan ssubscribe stats strlen subscribe substr sunion sunionstore
    sunsubscribe swapdb sync time touch transaction ttl type unlink unsubscribe unwatch vadd vcard vdim vemb
    verbosity version vgetattr vinfo vismember vlinks vrandmember vrange vrem vsetattr vsim wait waitaof watch
    xack xackdel xadd xautoclaim xcfgset xclaim xdel xdelex xgroup xinfo xlen xpending xrange xread xreadgroup
    xrevrange xsetid xtrim zadd zcard zcount zdiff zdiffstore zincrby zinter zintercard zinterstore zlexcount
    zmpop zmscore zpopmax zpopmin zrandmember zrange zrangebylex zrangebyscore zrangestore zrank zrem
    zremrangebylex zremrangebyrank zremrangebyscore zrevrange zrevrangebylex zrevrangebyscore zrevrank zscan
    zscore zunion zunionstore
  ))
  # a command of a Redis module: `JSON.SET`
  @modules ~w(bf cf cms ft graph json tdigest topk ts vset)
  # MongoDB, and the names its drivers give to an operation
  @mongodb MapSet.new(~w(
    aborttransaction aggregate authenticate buildinfo bulkwrite collmod collstats committransaction compact
    connectionstatus count countdocuments create createcollection createindex createindexes createuser
    currentop dbstats delete deletemany deleteone distinct drop dropcollection dropdatabase dropindex
    dropindexes endsessions estimateddocumentcount explain find findandmodify findone findoneanddelete
    findoneandreplace findoneandupdate getmore getparameter hello hostinfo insert insertmany insertone
    ismaster killcursors killop listcollections listdatabases listindexes mapreduce ping reindex remove
    renamecollection replaceone runcommand rungetmore saslcontinue saslstart save serverstatus startsession
    update updatemany updateone usersinfo validate watch
  ))
  # the ones whose first field has the name of the collection: `{"find":"users"}`
  @on_collection MapSet.new(~w(
    aggregate collmod collstats compact count create createindexes delete distinct drop dropindexes find
    findandmodify insert listindexes mapreduce reindex update validate
  ))

  @doc "The lists, by their name in the contract."
  @spec lists() :: %{String.t() => [String.t()]}
  def lists do
    %{
      "redis_commands" => Enum.sort(@redis),
      "redis_modules" => @modules,
      "mongodb_commands" => Enum.sort(@mongodb),
      "mongodb_on_collection" => Enum.sort(@on_collection)
    }
  end

  @spec redis?(String.t()) :: boolean()
  def redis?(word) do
    word = String.downcase(word, :ascii)
    MapSet.member?(@redis, word) or module?(:binary.split(word, "."))
  end

  defp module?([module, command]) when module in @modules and byte_size(command) in 1..20,
    do: name?(command)

  defp module?(_word), do: false

  defp name?(<<c, rest::binary>>) when c in ?a..?z or c == ?_, do: name?(rest)
  defp name?(rest), do: rest == ""

  @spec mongodb?(String.t()) :: boolean()
  def mongodb?(word), do: MapSet.member?(@mongodb, String.downcase(word, :ascii))

  @doc "Is the value of its first field the name of a collection?"
  @spec on_collection?(String.t()) :: boolean()
  def on_collection?(word), do: MapSet.member?(@on_collection, String.downcase(word, :ascii))
end
