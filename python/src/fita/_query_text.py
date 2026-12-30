"""The query of a database span (``db.query.text``, ``db.statement``) without the values written in it
(``contract/driver_text.json``, ``queries``): the app writes some by hand, and some instrumentations put each
parameter in the place of its placeholder. What the query does stays: the words, the names and the placeholders.

It goes forward over the text, once, and an end that isn't there takes everything up to the end.
"""

from __future__ import annotations

import re
from collections.abc import Mapping
from typing import Any

from ._document import (
    MAX_OUT,
    TEXT_STOP,
    Piece,
    Read,
    document,
    is_mongo,
    mongo_document,
    rewrite,
    word_end,
)
from ._redact import around_secrets, make_policy
from ._statement import LETTER, SPACES, TAG, WIDE, closes, has_table_in, is_escape_mark, is_name, number_end

# the names of a secret the app didn't have to say: a span goes through the app's own policy later
_POLICY = make_policy()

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

_WORD_CHAR = re.compile(rf"[{LETTER}]")
_PLACEHOLDER = re.compile(r"[$?:][0-9]+")
_DOLLAR_TAG = re.compile(TAG)
_PREFIX = re.compile(r"[enxb]|n?q", re.IGNORECASE)
_COMMENT_MARK = re.compile(r"/\*|\*/")
_AFTER_NAME = re.compile(rf"""[{LETTER}"`\]]""")
_IS_DOCUMENT = re.compile(rf"[{SPACES}]*[{{\[]")
_NO_SPACE = re.compile(rf"[^{SPACES}]")
_WORDS = re.compile(rf"[^{SPACES}]+")
_PAIRS = {"[": "]", "(": ")", "<": ">", "{": "}"}


def _plain(word: str, other: str) -> re.Pattern[str]:
    """What stays as it is and only has to be passed over, many pieces at once: a word that no text comes right after,
    the signs, and what looks like the start of something else and isn't."""
    return re.compile(
        rf"""(?:(?:{word})[{LETTER}$@#]*(?![{LETTER}$@#'&])|[^{LETTER}$@#'"`/.:?-]|\.(?![0-9])|:(?![0-9])|\?[0-9]*{other})+"""
    )


_PLAIN = _plain(rf"[A-Za-z_@{WIDE}]|#(?![0-9])", r"|-(?!-)|/(?!\*)")
_PLAIN_MYSQL = _plain(rf"[A-Za-z_@{WIDE}]", r"|-(?!-)|/(?!\*)")


def _past(text: str, mark: str, start: int) -> int:
    """After the first ``mark`` from ``start`` on, or the end of the text."""
    at = text.find(mark, start)
    return len(text) if at < 0 else at + len(mark)


def _line_end(text: str, start: int) -> int:
    at = text.find("\n", start)
    return len(text) if at < 0 else at


def _text_end(text: str, start: int, quote: str, escapes: bool | None) -> int:
    """After the quote that closes the text that starts at ``start``. ``escapes`` says whether a backslash escapes a
    quote in this database, or ``None`` when nobody said which one it is."""
    if is_escape_mark(text, start, quote):
        return start + 2
    while stop := TEXT_STOP.search(text, start):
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


def _sql(system: str, query: str) -> Read:
    mysql = system.startswith(_LIKE_MYSQL)
    # SQLite takes a text between double quotes, and GORM writes its values so
    texts = mysql or has_table_in(query, "`")
    escapes = True if mysql else False if system.startswith(_PLAIN_BACKSLASH) else None

    def comment(text: str, at: int) -> Piece | None:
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

    def quoted(text: str, at: int) -> Piece:
        c = text[at]
        if c == "'" or (c == '"' and texts):
            return _text_end(text, at + 1, c, escapes), "?"
        end = text.find(c, at + 1)
        if end < 0:
            return len(text), "?"
        return end + 1, None if end == at + 1 or is_name(text, at + 1, end) else "?"

    def word(text: str, at: int) -> Piece:
        end = word_end(text, at)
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

    def read(text: str, at: int) -> Piece:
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
                return word_end(text, at + 1), None
            return number_end(text, at), "?"
        return word(text, at)

    return read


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


_FIRST_WORD = re.compile(rf"[{SPACES}]*([^{SPACES}{{\[]+)")


def _mongo_text(text: str) -> str:
    """MongoDB, as a text: ``find users {…}``, ``users.find({…})``. What is not a command becomes ``?``."""
    found = _FIRST_WORD.match(text)
    if not found or is_mongo(found.group(1).partition("(")[0].rpartition(".")[2]):
        return document(text)
    return "?" + document(text[found.end() :])


_COMMAND_START = re.compile(
    rf"[{SPACES}]*([A-Za-z][A-Za-z0-9_.-]{{0,29}})(?![^{SPACES}])(?:[{SPACES}]+([A-Za-z][A-Za-z_-]{{0,39}}:)?)?"
)
_HIDDEN_COMMAND = re.compile(r"([A-Za-z][A-Za-z0-9_.-]{0,29})(?: \?)*")


def _is_hidden(line: str) -> bool:
    found = _HIDDEN_COMMAND.fullmatch(line)
    return found is not None and _is_redis(found.group(1))


def _command(text: str) -> str:
    if len(text) <= MAX_OUT and all(map(_is_hidden, text.split("\n"))):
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
    return around_secrets(query, _POLICY, lambda text: _without_values(text, system, operation), "?")


def _without_values(query: str, system: str, operation: str) -> str:
    name = system.lower()
    if name.startswith(_COMMAND):
        return _command(query)
    is_document = _IS_DOCUMENT.match(query)
    if name.startswith("mongodb"):
        return mongo_document(query, operation) if is_document else _mongo_text(query)
    if is_document or name.startswith(_DOCUMENT):
        return document(query)
    return rewrite(query, _PLAIN_MYSQL if name.startswith(_LIKE_MYSQL) else _PLAIN, _sql(name, query))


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
    is_known = _is_redis if redis else is_mongo if system.startswith("mongodb") else None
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
            words += [word for query in queries.values() for word in _WORDS.findall(query[:MAX_OUT])[:1]]
        for unknown in dict.fromkeys(word for word in words if word != "?" and not is_known(word)):
            for written in (unknown, unknown.upper(), unknown.lower()):
                name = _hide_word(name, written)
                operations = {key: _hide_word(text, written) for key, text in operations.items()}
    hidden = {key: hide_query_values(query, system, operation) for key, query in queries.items()}
    return name, {**given, **operations, **hidden}
