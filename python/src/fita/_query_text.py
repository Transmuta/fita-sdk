"""The query of a database span (``db.query.text``, ``db.statement``) without the values written in it
(``contract/driver_text.json``, ``queries``): the app writes some by hand, and some instrumentations put each
parameter in the place of its placeholder. What the query does stays: the words, the names and the placeholders.

It goes forward over the text, once, and an end that isn't there takes everything up to the end.
"""

from __future__ import annotations

import re
from collections.abc import Callable, Mapping
from typing import Any

from ._driver_text import SPACES, closes, is_name, number_end

# The systems by how their name starts, as in the contract
_LIKE_MYSQL = ("mysql", "mariadb", "bigquery", "gcp.bigquery", "neo4j")
_PLAIN_BACKSLASH = (
    "postgres",
    "sqlite",
    "mssql",
    "microsoft.sql_server",
    "oracle",
    "cockroachdb",
    "db2",
    "ibm.db2",
    "h2",
    "hsqldb",
    "derby",
)
_DOCUMENT = ("mongodb", "elasticsearch", "opensearch", "dynamodb", "aws.dynamodb", "couchdb")
_COMMAND = ("redis", "valkey", "memcached")

# What goes out is at most this size, and what comes after it isn't read (`MAX_STRING`, in `_redact`)
_MAX_OUT = 32 * 1024

_LETTER = r"A-Za-z0-9_\u0080-\U0010ffff"
_WORD = re.compile(rf"[{_LETTER}$@#]+")
_WORD_CHAR = re.compile(rf"[{_LETTER}]")
_PLACEHOLDER = re.compile(r"[$?:][0-9]+")
_DOLLAR_TAG = re.compile(r"\$(?:[A-Za-z_\u0080-\U0010ffff][A-Za-z0-9_\u0080-\U0010ffff]*)?\$")
_PREFIX = re.compile(r"[enxb]|n?q", re.IGNORECASE)
_TEXT_STOP = re.compile(r"""['"\\]""")
_COMMENT_MARK = re.compile(r"/\*|\*/")
_FIELD = re.compile(rf"[{SPACES}]*:")
_AFTER_NAME = re.compile(rf"""[{_LETTER}"`\]]""")
_IS_DOCUMENT = re.compile(rf"[{SPACES}]*[{{\[]")
_NO_SPACE = re.compile(rf"[^{SPACES}]")
_WORDS = re.compile(rf"[^{SPACES}]+")
_PAIRS = {"[": "]", "(": ")", "<": ">", "{": "}"}


def _plain(word: str, other: str) -> re.Pattern[str]:
    """What stays as it is and only has to be passed over, many pieces at once: a word that no text comes right after,
    the signs, and what looks like the start of something else and isn't."""
    return re.compile(
        rf"""(?:(?:{word})[{_LETTER}$@#]*(?![{_LETTER}$@#'&])|[^{_LETTER}$@#'"`/.:?-]|\.(?![0-9])|:(?![0-9])|\?[0-9]*{other})+"""
    )


_PLAIN = _plain(r"[A-Za-z_@\u0080-\U0010ffff]|#(?![0-9])", r"|-(?!-)|/(?!\*)")
_PLAIN_MYSQL = _plain(r"[A-Za-z_@\u0080-\U0010ffff]", r"|-(?!-)|/(?!\*)")
_PLAIN_DOCUMENT = re.compile(
    rf"""(?:[A-Za-z_$@#\u0080-\U0010ffff][{_LETTER}$@#]*|[^{_LETTER}$@#'".-]|[.-](?![0-9]))+"""
)


def _past(text: str, mark: str, start: int) -> int:
    """After the first ``mark`` from ``start`` on, or the end of the text."""
    at = text.find(mark, start)
    return len(text) if at < 0 else at + len(mark)


def _line_end(text: str, start: int) -> int:
    at = text.find("\n", start)
    return len(text) if at < 0 else at


def _word_end(text: str, at: int) -> int:
    found = _WORD.match(text, at)
    return found.end() if found else at


def _text_end(text: str, start: int, quote: str, escapes: bool | None) -> int:
    """After the quote that closes the text that starts at ``start``. ``escapes`` says whether a backslash escapes a
    quote in this database, or ``None`` when nobody said which one it is."""
    while stop := _TEXT_STOP.search(text, start):
        at = stop.start()
        start = at + 1
        doubled = text.startswith(quote, start)
        if text[at] == "\\":
            if escapes is None and doubled:
                # where this text ends depends on the database
                return len(text)
            if escapes or (escapes is None and text.startswith("\\", start)):
                start += 1
        elif text[at] == quote:
            if doubled:
                start += 1
            elif closes(text, at):
                return start
    return len(text)


def _comment_end(text: str, start: int) -> int:
    """The end of a comment, which may have others inside it."""
    depth = 1
    for mark in _COMMENT_MARK.finditer(text, start):
        depth += 1 if mark.group() == "/*" else -1
        if depth == 0:
            return mark.end()
    return len(text)


# A piece of the query: where it ends and, when it isn't to stay, what goes in its place
_Piece = tuple[int, "str | None"]
_Read = Callable[[str, int], _Piece]


def _rewrite(text: str, plain: re.Pattern[str], read: _Read, value: str = "?") -> str:
    """The text with each piece as ``read`` says, what ``plain`` matches as it is and ``value`` for each number."""
    out: list[str] = []
    done = at = size = 0
    while size + at - done <= _MAX_OUT:
        if passed := plain.match(text, at):
            at = passed.end()
        if at >= len(text):
            break
        end, instead = (number_end(text, at), value) if "0" <= text[at] <= "9" else read(text, at)
        if instead is not None:
            out += (text[done:at], instead)
            size += at - done + len(instead)
            done = end
        at = end
    out.append(text[done : done + _MAX_OUT + 1])
    return "".join(out)[: _MAX_OUT + 1]


def _sql(system: str) -> _Read:
    mysql = system.startswith(_LIKE_MYSQL)
    escapes = True if mysql else False if system.startswith(_PLAIN_BACKSLASH) else None

    def comment(text: str, at: int) -> _Piece | None:
        if text.startswith("--", at) and not (mysql and _NO_SPACE.match(text, at + 2)):
            return _line_end(text, at), "-- ?" if mysql else "--?"
        if mysql and text[at] == "#":
            return _line_end(text, at), "#?"
        # `#tmp1` is a name in SQL Server, and `#7` isn't in any
        if text[at] == "#" and "0" <= text[at + 1 : at + 2] <= "9":
            return number_end(text, at + 1), "#?"
        if text.startswith("/*", at):
            end = _comment_end(text, at + 2)
            return end, "/*?*/" if end >= at + 4 and text.endswith("*/", at, end) else "/*?"
        return None

    def quoted(text: str, at: int) -> _Piece:
        c = text[at]
        if c == "'" or (c == '"' and mysql):
            return _text_end(text, at + 1, c, escapes), "?"
        end = text.find(c, at + 1)
        if end < 0:
            return len(text), "?"
        return end + 1, None if end == at + 1 or is_name(text, at + 1, end) else "?"

    def word(text: str, at: int) -> _Piece:
        end = _word_end(text, at)
        if end == at:
            return at + 1, None
        name = text[at:end].lower() if end - at <= 2 else ""
        if name == "u" and text.startswith("&'", end):
            return _text_end(text, end + 2, "'", escapes), "?"
        if not text.startswith("'", end) or not _PREFIX.fullmatch(name):
            return end, None
        if name.endswith("q"):
            opening = text[end + 1 : end + 2]
            return _past(text, _PAIRS.get(opening, opening) + "'", end + 2), "?"
        return _text_end(text, end + 1, "'", True if name == "e" else escapes), "?"

    def read(text: str, at: int) -> _Piece:
        c = text[at]
        if c in "'\"`":
            return quoted(text, at)
        if c in "-#/" and (piece := comment(text, at)):
            return piece
        if c in "$?" or (c == ":" and not (at > 0 and _WORD_CHAR.match(text, at - 1))):
            if placeholder := _PLACEHOLDER.match(text, at):
                return placeholder.end(), None
            if c == "$" and (tag := _DOLLAR_TAG.match(text, at)):
                return _past(text, tag.group(), tag.end()), "?"
        if c == "." and "0" <= text[at + 1 : at + 2] <= "9":
            # `users.2fa`: the name goes on
            if at > 0 and _AFTER_NAME.match(text, at - 1):
                return _word_end(text, at + 1), None
            return number_end(text, at), "?"
        return word(text, at)

    return read


def _value(text: str, at: int) -> _Piece:
    """A piece of a document: a text, a number or a word."""
    c = text[at]
    if c in "\"'":
        end, field = _text_of(text, at)
        return end, None if field else '"?"'
    start = at + (c == "-")
    if (end := number_end(text, start)) > start:
        return end, '"?"'
    return max(_word_end(text, at), at + 1), None


def _text_of(text: str, at: int) -> tuple[int, str]:
    """The end of the text of a document that starts at ``at`` and, when it is the name of a field, that name."""
    end = at + 1
    while (stop := _TEXT_STOP.search(text, end)) and stop.group() != text[at]:
        end = stop.end() + (stop.group() == "\\")
    if not stop:
        return len(text), ""
    is_field = _FIELD.match(text, stop.end()) and is_name(text, at + 1, stop.start())
    return stop.end(), text[at + 1 : stop.start()] if is_field else ""


# The commands whose first field has the name of the collection: `{"find":"users"}`
ON_COLLECTION = frozenset(
    """
    aggregate collmod collstats compact count create createindexes delete distinct drop dropindexes find
    findandmodify insert listindexes mapreduce reindex update validate
    """.split()
)
# The commands of MongoDB, and the names its drivers give to an operation
MONGO = ON_COLLECTION.union(
    """
    aborttransaction authenticate buildinfo bulkwrite committransaction connectionstatus countdocuments
    createcollection createindex createuser currentop dbstats deletemany deleteone dropcollection dropdatabase
    dropindex endsessions estimateddocumentcount explain findone findoneanddelete findoneandreplace findoneandupdate
    getmore getparameter hello hostinfo insertmany insertone ismaster killcursors killop listcollections
    listdatabases ping remove renamecollection replaceone runcommand rungetmore saslcontinue saslstart save
    serverstatus startsession updatemany updateone usersinfo watch
    """.split()
)
# The commands of Redis, Valkey and Memcached, and the names their clients give to an operation
REDIS = frozenset(
    """
    acl add append asking auth batch bgrewriteaof bgsave bitcount bitfield bitfield_ro bitop bitpos blmove blmpop
    blpop brpop brpoplpush bzmpop bzpopmax bzpopmin cas client close cluster command commandlog config connect copy
    dbsize debug decr decrby del delete delex delifeq digest discard disconnect dump echo eval eval_ro evalsha
    evalsha_ro exec execute exists expire expireat expiretime failover fcall fcall_ro flush_all flushall flushdb
    function gat gats geoadd geodist geohash geopos georadius georadius_ro georadiusbymember georadiusbymember_ro
    geosearch geosearchstore get getbit getdel getex getrange gets getset hdel hello hexists hexpire hexpireat
    hexpiretime hget hgetall hgetdel hgetex hincrby hincrbyfloat hkeys hlen hmget hmset hotkeys hpersist hpexpire
    hpexpireat hpexpiretime hpttl hrandfield hscan hset hsetex hsetnx hstrlen httl hvals incr incrby incrbyfloat
    info keys lastsave latency lcs lindex linsert llen lmove lmpop lolwut lpop lpos lpush lpushx lrange lrem lset
    ltrim ma md me memory mg mget migrate mn module monitor move ms mset msetex msetnx multi object persist pexpire
    pexpireat pexpiretime pfadd pfcount pfdebug pfmerge pfselftest ping pipeline prepend psetex psubscribe psync
    pttl publish pubsub punsubscribe quit randomkey readonly readwrite rename renamenx replace replconf replicaof
    reset restore role rpop rpoplpush rpush rpushx sadd save scan scard script sdiff sdiffstore select set setbit
    setex setnx setrange shutdown sinter sintercard sinterstore sismember slaveof slowlog smembers smismember smove
    sort sort_ro spop spublish srandmember srem sscan ssubscribe stats strlen subscribe substr sunion sunionstore
    sunsubscribe swapdb sync time touch transaction ttl type unlink unsubscribe unwatch vadd vcard vdim vemb
    verbosity version vgetattr vinfo vismember vlinks vrandmember vrange vrem vsetattr vsim wait waitaof watch xack
    xackdel xadd xautoclaim xcfgset xclaim xdel xdelex xgroup xinfo xlen xpending xrange xread xreadgroup xrevrange
    xsetid xtrim zadd zcard zcount zdiff zdiffstore zincrby zinter zintercard zinterstore zlexcount zmpop zmscore
    zpopmax zpopmin zrandmember zrange zrangebylex zrangebyscore zrangestore zrank zrem zremrangebylex
    zremrangebyrank zremrangebyscore zrevrange zrevrangebylex zrevrangebyscore zrevrank zscan zscore zunion
    zunionstore
    """.split()
)
# A command of a Redis module: `JSON.SET`
MODULES = ("bf", "cf", "cms", "ft", "graph", "json", "tdigest", "topk", "ts", "vset")
_OF_MODULE = re.compile(rf"(?:{'|'.join(MODULES)})\.[a-z_]{{1,20}}")


def _is_redis(word: str) -> bool:
    return word.lower() in REDIS or _OF_MODULE.fullmatch(word.lower()) is not None


def _is_mongo(word: str) -> bool:
    return word.lower() in MONGO


def _document(text: str) -> str:
    return _rewrite(text, _PLAIN_DOCUMENT, _value, '"?"')


_FIRST_TEXT = re.compile(rf"""[{SPACES}{{\[]*(?=["'])""")
_COLLECTION = re.compile(rf"""[{SPACES}]*:[{SPACES}]*(["'])""")


def _mongo_document(text: str, operation: str) -> str:
    """A command of MongoDB as a document: its first field is the name of the command. ``operation`` is what the span
    says it does, when it says it."""
    found = _FIRST_TEXT.match(text)
    first = found.end() if found else -1

    def read(text: str, at: int) -> _Piece:
        if at != first:
            return _value(text, at)
        end, field = _text_of(text, at)
        if not field:
            return end, '"?"'
        if operation and operation != field:
            return end, None
        # a command that isn't one is what somebody sent
        if operation and not _is_mongo(field):
            return end, '"?"'
        if field.lower() in ON_COLLECTION and (value := _COLLECTION.match(text, end)):
            close = text.find(value.group(1), value.end())
            if close > value.end() and is_name(text, value.end(), close):
                return close + 1, None
        return end, None

    return _rewrite(text, _PLAIN_DOCUMENT, read, '"?"')


_FIRST_WORD = re.compile(rf"[{SPACES}]*([^{SPACES}{{\[]+)")


def _mongo_text(text: str) -> str:
    """MongoDB, as a text: ``find users {…}``, ``users.find({…})``. What is not a command becomes ``?``."""
    found = _FIRST_WORD.match(text)
    if not found or _is_mongo(found.group(1).partition("(")[0].rpartition(".")[2]):
        return _document(text)
    return "?" + _document(text[found.end() :])


_COMMAND_START = re.compile(
    rf"[{SPACES}]*([A-Za-z][A-Za-z0-9_.-]{{0,29}})(?![^{SPACES}])(?:[{SPACES}]+([A-Za-z][A-Za-z_-]{{0,39}}:)?)?"
)
_HIDDEN_COMMAND = re.compile(r"([A-Za-z][A-Za-z0-9_.-]{0,29})(?: \?)*")


def _is_hidden(line: str) -> bool:
    found = _HIDDEN_COMMAND.fullmatch(line)
    return found is not None and _is_redis(found.group(1))


def _command(text: str) -> str:
    if len(text) <= _MAX_OUT and all(map(_is_hidden, text.split("\n"))):
        return text
    found = _COMMAND_START.match(text)
    if not found or not _is_redis(found.group(1)):
        return "?"
    name, prefix = found.group(1), found.group(2) or ""
    if not prefix and not _NO_SPACE.search(text, found.end()):
        return name
    return f"{name} {'' if name.lower() == 'auth' else prefix}?"


def hide_query_values(query: str, system: str, operation: str = "") -> str:
    """The query without the values in it. ``system`` is the span's ``db.system.name``, or ``db.system``, and
    ``operation`` what it says the query does."""
    name = system.lower()
    if name.startswith(_COMMAND):
        return _command(query)
    is_document = _IS_DOCUMENT.match(query)
    if name.startswith("mongodb"):
        return _mongo_document(query, operation) if is_document else _mongo_text(query)
    if is_document or name.startswith(_DOCUMENT):
        return _document(query)
    return _rewrite(query, _PLAIN_MYSQL if name.startswith(_LIKE_MYSQL) else _PLAIN, _sql(name))


def _hide_word(text: str, word: str) -> str:
    """The text with ``word`` as ``?``, where it is a whole word."""
    out: list[str] = []
    done = 0
    at = text.find(word)
    while at >= 0:
        end = at + len(word)
        if not (at > 0 and _WORD_CHAR.match(text, at - 1)) and not _WORD_CHAR.match(text, end):
            out += (text[done:at], "?")
            done = end
        at = text.find(word, end)
    return "".join(out) + text[done:]


def hide_span_query(name: str, attributes: Mapping[str, Any] | None) -> tuple[str, Mapping[str, Any] | None]:
    """The name and the attributes of a span, without the values of its query."""
    given = attributes or {}
    said = given.get("db.system.name")
    if said is None:
        said = given.get("db.system")
    system = said.lower() if isinstance(said, str) else ""
    redis = system.startswith(_COMMAND)
    is_known = _is_redis if redis else _is_mongo if system.startswith("mongodb") else None
    queries = {key: given[key] for key in ("db.query.text", "db.statement") if isinstance(given.get(key), str)}
    operations = {
        key: given[key] for key in ("db.operation.name", "db.operation") if is_known and isinstance(given.get(key), str)
    }
    if not queries and not operations:
        return name, attributes
    operation = next(iter(operations.values()), "")
    # some instrumentations name the span after the beginning of the query
    if "'" in name or '"' in name or any(query.startswith(name) for query in queries.values()):
        name = hide_query_values(name, system, operation)
    if is_known:
        # a command nobody knows is what somebody sent, and goes to the operation and to the name
        words = [word for text in operations.values() for word in _WORDS.findall(text)]
        if redis:
            words += [word for query in queries.values() for word in _WORDS.findall(query[:_MAX_OUT])[:1]]
        for unknown in dict.fromkeys(word for word in words if word != "?" and not is_known(word)):
            for written in (unknown, unknown.upper(), unknown.lower()):
                name = _hide_word(name, written)
                operations = {key: _hide_word(text, written) for key, text in operations.items()}
    hidden = {key: hide_query_values(query, system, operation) for key, query in queries.items()}
    return name, {**given, **operations, **hidden}
