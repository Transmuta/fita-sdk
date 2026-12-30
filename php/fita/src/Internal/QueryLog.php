<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The queries an ORM logs, without the values in them (`query_logs` and `items`, in `contract/driver_text.json`): the
 * query stays, and its parameters, written after it, go away, with the values the app wrote by hand.
 *
 * What says that a text is one of them is its shape: what the ORM writes before the query, or a whole statement at the
 * beginning of the text or of a line. `User Load balancer (2ms)` and `args=(1, 2)` are the app's own words.
 *
 * @internal
 */
final class QueryLog
{
    /** The colours of a terminal, also written out: Rails, GORM and TypeORM put them in the middle of the query. */
    private const COLOR = '/' . Secrets::COLOR . '/';

    /** What comes before a query, and nothing else. What the contract counts in characters is in bytes, 4 for each. */
    private const CERTAIN = '(?:'
        // Ecto: `QUERY OK source="users" db=0.5ms idle=12.3ms`, and the query in the next line
        . 'QUERY (?:OK|ERROR)(?=[^\n]{0,1200} db=\d)[^\n]{0,2000}?(?:\n|\\\\n| (?=(?i:select|insert|update|delete|with)' . StatementStart::SPACE . '))'
        // GORM
        . '|\[\d{1,9}(?:\.\d{1,9})?ms\] \[rows:-?\d{0,18}\] '
        // Prisma, and TypeORM's debug
        . '|prisma:query |typeorm:query:(?:log|error|slow) '
        // EF Core
        . '|CommandTimeout=\'\d{1,9}\'\]' . StatementStart::SPACE . '{0,4}'
        // knex's debug
        . '|__knexQueryUid\\\\?["\']?: ?\\\\?["\'][\w-]{1,50}\\\\?["\'],' . StatementStart::SPACE . '{0,20}\\\\?["\']?sql\\\\?["\']?: ?\\\\?["\'`]'
        . ')';

    /** What an app may write too: only before a statement. */
    private const MAYBE = '(?:'
        // Rails: `User Load (0.5ms)  SELECT …`
        . '\(\d{1,9}(?:\.\d{1,9})?ms\)' . StatementStart::SPACE . '{1,4}'
        // SQLite, with the statement in the next line
        . '|\bno such (?:function|table|column|module): [^\n\\\\]{1,1200}+(?:\n|\\\\n)'
        // TypeORM and Drizzle, and Hibernate
        . '|\b[Qq]uery(?: failed| is slow)?: |Hibernate: |\[Hibernate\] |\bSlow query took \d{1,18} milliseconds \['
        // Hibernate 5
        . '|\bSlowQuery: \d{1,18} milliseconds\. SQL: \''
        . ')';

    /**
     * The groups are the ones with parameters of their own after the query: Sequelize, which writes them with nothing
     * around (`…; "ana", 41`); Django, `(0.001) SELECT …; args=('ana',); alias=default`; and Doctrine's. And SQLite,
     * which did not understand the statement: it comes in the next line, or in GRDB's error between backticks.
     */
    private const LEAD = '/(?:(?<certain>' . self::CERTAIN . ')'
        . '|(?<sequelize>Execut(?:ing|ed) \((?:default|[0-9a-f-]{36})\): )'
        . '|(?<django>\(\d{1,9}\.\d{3}\) )'
        . '|(?<sqlite>": syntax error(?:\n|\\\\n)|\bwhile executing `)'
        . '|(?<doctrine>Executing (?:statement|query): )'
        . '|' . self::MAYBE . ')/';

    /** Any of the words a query starts with, for a log that is known to be of one. */
    private const VERB = '/\G' . StatementStart::SPACE . '*+(?:select|insert|replace|merge|update|delete|with|call|do|create|alter|drop|set|show|explain|pragma|truncate|values|exec|execute|begin)\b/i';

    private const BLANKS = '/\G' . StatementStart::SPACE . '{0,20}/';

    private const WRITTEN_WORD = '/\G' . StatementStart::SPACE . '{0,20}([a-z]{5,7})(?=' . StatementStart::SPACE . ')/i';
    private const MISSPELT = ['select', 'insert', 'update', 'delete'];

    /** One letter away from them too, and words of an app: `elect`, `invert 5 images`, `updated 5 users`. */
    private const WORDS = '/\A(?:elect|invert|inset|(?:select|insert|update|delete)[sdr])\z/';

    /** Where the query was called from, in the next line: `↳ app/models/user.rb:12`. And the stack. */
    private const CALLER = '/(?:\n|\\\\n)(?:' . StatementStart::SPACE . '{0,20}↳|' . StatementStart::SPACE . '{1,20}at )/';

    /** How the app writes them after the query, `… | Bindings: ana, 41 | Time: 0.5ms`: with no quotes to say where one ends. */
    private const BINDINGS = '/\bbindings: /i';

    /** How long the query took, at the end of the text. */
    private const TIME = '/[|,;( \t]++time: ?[\d.]++ ?(?:ms|s)?[)\]\s]*+\z/i';

    /** What is between the query and its parameters. */
    private const AFTER_QUERY = '/; (?=\\\\*+"|[\d{[-]|(?:null|true|false)\b)/';
    private const DJANGO_ARGS = '/; args=(?=[[({])/';
    private const DOCTRINE_ARGS = '/ \(parameters: /';

    /** SQLAlchemy's parameters, in a log of their own: `[generated in 0.00012s] ('ana', 41)`. */
    private const ENGINE = '/\[(?:generated in|cached since|insertmanyvalues|no key|caching disabled|raw sql|dialect (?:(?!' . StatementStart::SPACE . ').){1,100} does not support caching)(?: [^\]\n]{1,200}+)?\] (?=[[({])/';

    /** The same with the logger's name to say it: an older SQLAlchemy's parameters, and the rows it read. */
    private const ROW = '/\G' . StatementStart::SPACE . '*+(?:Row )?(?=[[({])/';

    /** Only that, from the start to the end: `[app] (0.001) SELECT …` is not. */
    private const WHOLE_ROW = '/\A' . StatementStart::SPACE . '*+(?:Row )?[[({]' . StatementStart::SPACE . '*+(?:["\'\d[({<-]|\w++\(|None|True|False|nil|null|true|false)/';

    private const ROW_END = '/\G[\])}]' . StatementStart::SPACE . '*+\z/';

    /** The database's name, which ends the line in the newer ones, and may be written in a value of the older ones. */
    private const ALIAS_END = '/\A; alias=(?:(?!' . StatementStart::SPACE . ')[^\'"()[\]{},;])++' . StatementStart::SPACE . '*+\z/';

    private const CLOSER = ['[' => ']', '(' => ')', '{' => '}'];

    private const CONDITION = 'where' . StatementStart::GAP . '[^\n]{0,1200}?(?:[=<>]|\bin' . StatementStart::MAYBE . '\(|\bi?like\b|\bbetween\b|\bis' . StatementStart::GAP . '(?:not' . StatementStart::GAP . ')?null\b)';

    /** `left join b on`. */
    private const JOINED = '(?:(?:left|right|full|inner|outer|cross|natural)' . StatementStart::GAP . '){0,3}join' . StatementStart::GAP . StatementStart::TABLE . StatementStart::ALIAS . StatementStart::GAP . '(?:on|using)\b';

    /** What follows the table of a `select`, in a statement and not in a sentence ("select a plan from the list"). */
    private const AFTER_TABLE = '/' . StatementStart::PIECES . '\G' . StatementStart::GAP . 'from' . StatementStart::GAP . StatementStart::TABLE . StatementStart::ALIAS
        . '(?:,' . StatementStart::MAYBE . '\(' . StatementStart::MAYBE . 'values' . StatementStart::MAYBE . '\(|' . StatementStart::GAP . '(?:' . self::CONDITION
        . '|' . self::JOINED
        . '|(?:order|group)' . StatementStart::GAP . 'by\b'
        . '|(?:limit|offset)' . StatementStart::GAP . '[\d$?:@]))/i';

    /** The other statements, when nothing else says that the text is one. */
    private const WHOLE = '/' . StatementStart::PIECES . '\G(?:'
        . StatementStart::INTO . '(?:' . StatementStart::GAP . 'as' . StatementStart::GAP . '[\w"]{1,60})?' . StatementStart::MAYBE
        . '(?:\([^()]{1,8000}+\)' . StatementStart::MAYBE . ')?(?:values|select|default|overriding|set)\b'
        . '|' . StatementStart::UPDATE . StatementStart::TABLE . StatementStart::ALIAS . '(?:' . StatementStart::GAP . self::JOINED . '[^\n]{1,1200}?)?' . StatementStart::GAP . 'set' . StatementStart::GAP . '(?&column)' . StatementStart::MAYBE . '='
        . '|' . StatementStart::DELETE . StatementStart::TABLE . StatementStart::ALIAS . StatementStart::GAP . '(?:' . self::CONDITION . '|using\b)'
        . '|merge' . StatementStart::GAP . 'into' . StatementStart::GAP . StatementStart::TABLE . StatementStart::ALIAS . StatementStart::GAP . 'using'
        . '(?:' . StatementStart::MAYBE . '\(' . StatementStart::MAYBE . '(?:select|values|with)\b|' . StatementStart::GAP . StatementStart::TABLE . StatementStart::ALIAS . StatementStart::GAP . 'on\b[^\n]{1,1200}?=)'
        . '|with' . StatementStart::GAP . '(?:recursive' . StatementStart::GAP . ')?' . StatementStart::TABLE . StatementStart::MAYBE . '(?:\([^()]{1,4000}+\)' . StatementStart::MAYBE . ')?as' . StatementStart::MAYBE
        . '(?:(?:not' . StatementStart::GAP . ')?materialized' . StatementStart::MAYBE . ')?\(' . StatementStart::MAYBE . '(?:select|insert|update|delete|values)\b'
        . '|do' . StatementStart::GAP . '(?:cast|convert|sleep|get_lock|release_lock|json_\w{1,30})\('
        . ')/i';

    private const FROM = '/' . StatementStart::PIECES . StatementStart::GAP . 'from' . StatementStart::GAP . '/i';

    /** What may be before a whole statement: the beginning, a line, or what a logger writes (`DEBUG: `, `[db] `). */
    private const BEFORE = '/(?:\A|\n|\\\\n|[:\])>|]|\*\/)' . StatementStart::SPACE . '{0,4}\z/';

    /** The same, and what a program writes between two errors, or before one that is in a list, an object or brackets. */
    private const JOINED_BY = '/(?:\A|\n|\\\\n|[:\])>|;,([]|\*\/|["\'`]|' . StatementStart::SPACE . '-|caused by)' . StatementStart::SPACE . '{0,4}\z/i';

    /** How far back those look, in bytes: `caused by` and 4 of the widest spaces. */
    private const BACK = 21;

    /** A library's error, whose statement ends where it says (`DriverStatement`). */
    private const REPEATED = '/(?:\[SQL|### SQL|Failed query): \z/';

    /** ` - ` and what a driver says, and not the rest of a subtraction (`a - b and`). */
    private const BY_DASH = '/ - (?![\w."$?:]+' . StatementStart::SPACE . '*+(?:\z|[,)=<>;+*\/|-]|(?:and|or|from|as|then|where|order|group|limit)\b))(?=[a-z])/i';

    /** A text worth reading has the word of a statement, or of what an ORM writes around one. */
    private const MAY_BE = '/select|insert|update|delete|replace|merge|with' . StatementStart::SPACE . '|cast\(|call' . StatementStart::SPACE . '|do' . StatementStart::SPACE
        . '|create' . StatementStart::SPACE . '|alter' . StatementStart::SPACE . '|\] [[({]|\[rows:|execut|args=|query|hibernate|syntax error|\dms\)|\.\d{3}\) /i';

    /** The mark of a parameter: `?`, `$1`, `%s`, `%(name)s`, `:name`, `@name`. */
    public const PLACEHOLDER = '/\?|\$\d|%s|%\(\w|(?:' . StatementStart::SPACE . '|[(=,]):[a-z]|@\w/i';
    private const NUMBERED = '/\A\d{1,9}\z/';

    /** The loggers that only write queries, or where the queries go, by how their name starts. Doctrine's is PHP's own. */
    private const LOGGERS = '/\A(?:django\.db\.backends|sqlalchemy\.engine|org\.hibernate\.(?:sql|sql_slow|type|orm\.jdbc)|microsoft\.entityframeworkcore\.database\.command'
        . '|activerecord|ecto|gorm|prisma|typeorm|sequelize|knex|drizzle|doctrine)(?:\z|[.:])/i';

    /** The fields with a query's parameters. `instance` is the row, in what Sequelize gives its logger. */
    private const BINDS = ['params' => true, 'parameters' => true, 'binds' => true, 'bind' => true, 'bindings' => true, 'args' => true, 'values' => true, 'replacements' => true, 'instance' => true];

    /** The fields with the query. */
    private const QUERIES = ['sql' => true, 'query' => true, 'statement' => true, 'raw' => true];

    private readonly StatementStart $statements;

    private readonly StatementValues $values;

    /** Was there a query? */
    private bool $found = false;

    /** @var array{at: int, end: int, parameters: ?string, isGorm: bool, isEngine: bool}|null the last one found */
    private ?array $lead = null;

    /** @var array<string, int> where the next of each pattern is, or the end of the text */
    private array $next = [];

    /** @var array<string, int> */
    private array $marks = [];

    private function __construct(private readonly string $text, private readonly bool $isQuery, bool $mysql, private readonly bool $gorm = false)
    {
        $this->statements = new StatementStart($text);
        $this->values = new StatementValues($text, $mysql);
    }

    /**
     * The log of a query without its values. `$isQuery` is when the logger's name says it is one. With `$onlyLeads`, only
     * what comes after a lead is read: neither a whole statement nor a query at the start of the text.
     */
    public static function hide(string $text, bool $isQuery, bool $mysql, bool $gorm = false, ?Sequence $order = null, bool $onlyLeads = false): string
    {
        return self::read($text, $isQuery, $mysql, $gorm, $order, $onlyLeads) ?? $text;
    }

    /**
     * The values of every whole statement of the text, and not only of the first one: errors come one inside another, and
     * a log may have many. Each ends where the driver says something, at the start of a log, or at the quote it is
     * between. `$isJoined` says that the text has something of a database's already: only then does a ` - ` or a `; `
     * start another one, as in an app's own `job 7 - insert …` it does not.
     */
    public static function hideEachStatement(string $text, bool $mysql, bool $gorm, bool $isJoined): string
    {
        if (!self::mayBe($text)) {
            return $text;
        }
        try {
            $own = new self($text, false, $mysql, $gorm);
            $own->eachStatement($isJoined ? self::JOINED_BY : self::BEFORE);
        } catch (Unfinished) {
            return Redact::REDACTED;
        }

        return $own->values->end();
    }

    private function eachStatement(string $before): void
    {
        $size = strlen($this->text);
        for ($at = $this->wholeStatement(0, $before); $at < $size; $at = $this->wholeStatement(max($to, $at + 1), $before)) {
            $mark = $this->quoteBefore($at);
            $this->values->setInSingle(str_ends_with($mark, "'"));
            $closes = $mark === '' ? null : Objects::endOfQuoted($this->text, $at, $mark);
            $quote = $closes === null ? $size : $closes - strlen($mark);
            $end = $at;
            do {
                $to = min($quote, $this->nextLead($end)['at'], $this->next(self::CALLER, $end), $this->next(self::BY_DASH, $end), $this->next(StatementStart::SAID, $end));
                if ($to < $end) {
                    break;
                }
                $end = $this->values->hideIn($end, $to, true, $this->gorm, $at);
            } while ($end > $to);
        }
    }

    /** The quote right before the statement, with its backslashes, or nothing. */
    private function quoteBefore(int $at): string
    {
        return preg_match('/\\\\*+["\'`]\z/', substr($this->text, max(0, $at - 12), min($at, 12)), $m) === 1 ? $m[0] : '';
    }

    /** A text that is only a row, or the parameters alone (`('ana', 41)`), or `null` when it isn't one. */
    public static function hideRow(string $text): ?string
    {
        return self::opening($text, true);
    }

    /**
     * What the text of a query's logger has between the brackets it starts with: `[db] select …`. It goes after
     * everything else, or a statement and a driver's sentence that come later in the text would lose what says what they
     * are.
     */
    public static function hideOpening(string $text): string
    {
        return self::opening($text, false) ?? $text;
    }

    /** The text without what is inside the bracket that opens it, or `null` when it has none, or a lead before it. */
    private static function opening(string $text, bool $isWhole): ?string
    {
        // the brackets of what is already hidden open and close nothing
        $plain = new self(str_replace(Redact::REDACTED, str_repeat('x', strlen(Redact::REDACTED)), $text), true, false);
        $size = strlen($text);
        try {
            $row = $plain->after(self::ROW, 0);
            if (!isset(self::CLOSER[$plain->text[$row] ?? ''])) {
                return null;
            }
            $close = $plain->lastCloser($row, $size);
            if ($isWhole && ($plain->after(self::WHOLE_ROW, 0) === 0 || $close === $size || $plain->after(self::ROW_END, $close) === $close)) {
                return null;
            }
            $lead = (new self($text, true, false))->nextLead(0)['at'];
        } catch (Unfinished) {
            return Redact::REDACTED;
        }

        return $lead < $size && (!$isWhole || $lead <= $row) ? null : substr($text, 0, $row + 1) . Redact::REDACTED . substr($text, $close);
    }

    /** May the text be the log of a query? Most aren't, and this is all they cost. */
    public static function mayBe(string $text): bool
    {
        return preg_match(self::MAY_BE, $text) !== 0;
    }

    /** Is this the name of the logger of an ORM's queries? */
    public static function isLogger(mixed $name): bool
    {
        return is_string($name) && preg_match(self::LOGGERS, $name) === 1;
    }

    /** Is the field the one with a query's parameters? */
    public static function isBind(string $name): bool
    {
        return isset(self::BINDS[strtolower($name)]);
    }

    /** Is the field the one with the query? */
    public static function isQueryField(string $name): bool
    {
        return isset(self::QUERIES[strtolower($name)]);
    }

    /**
     * Does the object have a query, with its parameters beside it? Laravel's query log, knex, Prisma's event, TypeORM's
     * error. Sequelize's second argument has them alone, and is known by its two flags.
     *
     * @param array<array-key, mixed> $fields
     */
    public static function hasQuery(array $fields): bool
    {
        if (is_bool($fields['plain'] ?? null) && is_bool($fields['raw'] ?? null)) {
            return true;
        }
        foreach ($fields as $name => $text) {
            if (is_string($text) && is_string($name) && self::isQueryField($name) && self::isStatement($text, self::isGorm($fields))) {
                return true;
            }
        }

        return false;
    }

    /**
     * What GORM gives a structured logger: `{"duration": "0.387ms", "rows": 2, "sql": "…"}`.
     *
     * @param array<array-key, mixed> $fields
     */
    public static function isGorm(array $fields): bool
    {
        return is_string($fields['sql'] ?? null) && array_key_exists('rows', $fields) && array_key_exists('duration', $fields);
    }

    /** Is the item's message a query that waits for its parameters? Laravel's `select … where "email" = ?`. */
    public static function waitsForParameters(mixed $message): bool
    {
        return is_string($message) && preg_match(self::PLACEHOLDER, $message) === 1 && self::isStatement($message);
    }

    /** Is the field one with the parameters of the query in the message: numbered, or a list? */
    public static function isListed(string $name, mixed $value): bool
    {
        return preg_match(self::NUMBERED, $name) === 1
            || (strtolower($name) === 'context' && is_array($value) && preg_grep(self::NUMBERED, array_keys($value), PREG_GREP_INVERT) === []);
    }

    /** Does the text start with a statement, or with the word of one with a letter wrong? */
    private static function isStatement(string $text, bool $orMisspelt = false): bool
    {
        try {
            $own = new self($text, false, false);
            $start = $own->pastComments(0);

            return $own->statements->isAt($start) || ($orMisspelt && $own->isMisspelt($start));
        } catch (Unfinished) {
            return true;
        }
    }

    /** The text without the colours of a terminal, or `null` if PCRE did not finish the search. */
    public static function withoutColors(string $text): ?string
    {
        return str_contains($text, 'm') && str_contains($text, '[') ? preg_replace(self::COLOR, '', $text) : $text;
    }

    /** The log without its values, or `null` when it isn't one. */
    private static function read(string $text, bool $isQuery, bool $mysql, bool $gorm, ?Sequence $order, bool $onlyLeads): ?string
    {
        if (!$isQuery && !self::mayBe($text)) {
            return null;
        }
        // the colours go out only when it is one of these logs
        $plain = self::withoutColors($text);
        if ($plain === null) {
            return Redact::REDACTED;
        }
        try {
            $own = new self($plain, $isQuery, $mysql, $gorm);
            $own->queries($order?->of($plain), $onlyLeads);
        } catch (Unfinished) {
            return Redact::REDACTED;
        }
        $out = $own->values->end();

        return $own->found || ($isQuery && $out !== $plain) ? $out : null;
    }

    /** The queries, in order. What comes first is what the text is: a lead further on may be in a value. */
    private function queries(?Sequence $order, bool $onlyLeads): void
    {
        $text = $this->text;
        $size = strlen($text);
        $first = $this->nextLead(0)['at'];
        $at = 0;
        if ($onlyLeads) {
            $at = 0;
        } elseif ($this->isQuery && $first > 0 && $this->startsQuery()) {
            $at = $this->hideQuery(0, null, isFirst: true);
        } else {
            $whole = $this->wholeStatement(0, self::BEFORE);
            if ($whole < $first && $order?->isBefore(0, $whole) !== true) {
                $at = $this->hideQuery($whole, null, isBare: true, isFirst: true);
            }
        }
        while (($lead = $this->nextLead($at))['at'] < $size) {
            if ($order?->isBefore($at, $lead['at']) === true) {
                return;
            }
            if ($lead['isEngine']) {
                $this->found = true;
                $at = $this->values->cover($lead['end'] + 1, $this->lastCloser($lead['end'], $this->seek("\n", $lead['end'])));
            } else {
                $at = $this->hideQuery($lead['end'], $lead['parameters'], texts: $this->gorm || $lead['isGorm']);
            }
        }
    }

    /**
     * Where an ORM writes what comes before a query, or before its parameters (SQLAlchemy), from `$from` on, which only
     * goes forward. At the end of the text, there is none.
     *
     * @return array{at: int, end: int, parameters: ?string, isGorm: bool, isEngine: bool}
     */
    private function nextLead(int $from): array
    {
        if ($this->lead === null || $this->lead['at'] < $from) {
            $this->lead = $this->findLead($from);
        }
        $engine = $this->next(self::ENGINE, $from);

        return $engine < $this->lead['at']
            ? ['at' => $engine, 'end' => $this->after(self::ENGINE, $engine), 'parameters' => null, 'isGorm' => false, 'isEngine' => true]
            : $this->lead;
    }

    /** @return array{at: int, end: int, parameters: ?string, isGorm: bool, isEngine: bool} */
    private function findLead(int $at): array
    {
        $size = strlen($this->text);
        while ($at < $size && ($m = $this->match(self::LEAD, $at)) !== null) {
            $at = $m[0][1] + strlen($m[0][0]);
            if ($this->isRepeated($at)) {
                continue;
            }
            $has = static fn (string $name): bool => ($m[$name][1] ?? -1) >= 0;
            $start = $this->pastComments($at);
            $isQuery = match (true) {
                $has('certain') || $this->statements->isAt($start) || $this->isMisspelt($start) => true,
                $has('django') && $this->seek('; alias=', $start) < $size => true,
                $this->isQuery || $has('sequelize') || $has('sqlite') || $has('doctrine') || ($has('django') && $this->seek('; args=', $start) < $size) => $this->after(self::VERB, $start) > $start,
                default => false,
            };
            if ($isQuery) {
                $parameters = match (true) {
                    $has('sequelize') => self::AFTER_QUERY,
                    $has('django') => self::DJANGO_ARGS,
                    $has('doctrine') => self::DOCTRINE_ARGS,
                    default => null,
                };

                return ['at' => $m[0][1], 'end' => $at, 'parameters' => $parameters, 'isGorm' => str_contains($m[0][0], '[rows:'), 'isEngine' => false];
            }
        }

        return ['at' => $size, 'end' => $size, 'parameters' => null, 'isGorm' => false, 'isEngine' => false];
    }

    /** Is the text of an ORM's logger a query with nothing before it? */
    private function startsQuery(): bool
    {
        $start = $this->pastComments(0);

        return $this->after(self::VERB, $start) > $start || $this->isMisspelt($start);
    }

    /**
     * Hides the values of the query that starts at `$from`, up to where it was called from, and the `$parameters` after
     * it, and says where it stopped. What looks like any of them inside a value isn't one. `$isBare` is when nothing
     * before the query says that it is one: what comes after it may be what the driver says. `$texts` is as in
     * `StatementValues`. `$isFirst` is when it is before any lead: it ends at the next one.
     */
    private function hideQuery(int $from, ?string $parameters, bool $isBare = false, ?bool $texts = null, bool $isFirst = false): int
    {
        $parameters ??= self::BINDINGS;
        $this->found = true;
        $size = strlen($this->text);
        for ($at = $from;;) {
            $opens = $this->next($parameters, $at);
            $to = min($this->next(self::CALLER, $at), $opens);
            if ($isBare) {
                $to = min($to, $this->next(self::BY_DASH, $at), $this->next(StatementStart::SAID, $at));
            }
            if ($isFirst) {
                $to = min($to, $this->nextLead($at)['at']);
            }
            $at = $this->values->hideIn($at, $to, true, $texts ?? $this->gorm, $from);
            if ($at > $to) {
                continue;
            }

            return $to === $size || $to !== $opens ? $to : $this->hideParameters($parameters, $opens);
        }
    }

    /** Hides the parameters whose separator is at `$opens`, and says where they end. */
    private function hideParameters(string $separator, int $opens): int
    {
        $size = strlen($this->text);
        $open = $this->after($separator, $opens);
        if ($separator === self::AFTER_QUERY) {
            return $this->values->cover($open, $size);
        }
        if ($separator === self::BINDINGS) {
            return $this->values->cover($open, $this->next(self::TIME, $open));
        }
        if ($separator === self::DOCTRINE_ARGS) {
            // their types come last, and a value may have the same words
            $types = strrpos($this->text, ', types: ', $open);
            $close = strrpos($this->text, ')', $open);

            return $this->values->cover($open, $types !== false ? $types : ($close !== false ? $close : $size));
        }
        $end = $this->seek("\n", $open);
        $line = substr($this->text, $open, $end - $open);
        $alias = strrpos($line, '; alias=');
        $isAlias = $alias !== false && $alias > 0 && preg_match(self::ALIAS_END, substr($line, $alias)) === 1;
        $this->values->cover($open + 1, $this->lastCloser($open, $isAlias ? $open + $alias : $end));

        return $end;
    }

    /** The start of the next whole statement, with nothing before it that says so, or the end of the text. */
    private function wholeStatement(int $at, string $isBefore): int
    {
        $text = $this->text;
        $size = strlen($text);
        for ($i = $this->next(StatementStart::FIRST_WORD, $at); $i < $size; $i = $this->next(StatementStart::FIRST_WORD, $i + 1)) {
            $before = substr($text, max(0, $i - self::BACK), min($i, self::BACK));
            if ($this->isRepeated($i) || preg_match($isBefore, $i > self::BACK ? '-' . $before : $before) !== 1) {
                continue;
            }
            if ($this->after(self::WHOLE, $i) > $i) {
                return $i;
            }
            if (strncasecmp(substr($text, $i, 6), 'select', 6) === 0) {
                $from = $this->next(self::FROM, $i);
                if ($this->after(self::AFTER_TABLE, $from) > $from) {
                    return $i;
                }
            }
        }

        return $size;
    }

    private function isRepeated(int $at): bool
    {
        return preg_match(self::REPEATED, substr($this->text, max(0, $at - 16), min($at, 16))) === 1;
    }

    /** After the comments at a place: Rails and sqlcommenter write some before the statement. */
    private function pastComments(int $at): int
    {
        while (substr_compare($this->text, '/*', $open = $this->after(self::BLANKS, $at), 2) === 0) {
            $end = $this->seek('*/', $open + 2);
            if ($end === strlen($this->text)) {
                break;
            }
            $at = $end + 2;
        }

        return $at;
    }

    /** `selct 'ana'`: a database repeats it, and the ORM logs it, only where something else says that it is a query. */
    private function isMisspelt(int $at): bool
    {
        if (preg_match(self::WRITTEN_WORD, $this->text, $m, 0, $at) !== 1) {
            return false;
        }
        $word = strtolower($m[1]);
        if (preg_match(self::WORDS, $word) === 1) {
            return false;
        }
        foreach (self::MISSPELT as $other) {
            if (self::isNear($word, $other)) {
                return true;
            }
        }

        return false;
    }

    /** Is the word the other with one letter missing, added or changed, or with two neighbours swapped? */
    private static function isNear(string $word, string $other): bool
    {
        $longer = strlen($word) - strlen($other);
        if ($word === $other || abs($longer) > 1) {
            return false;
        }
        $i = strspn($word ^ $other, "\0");
        if ($longer !== 0) {
            return substr($word, $i + max(0, $longer)) === substr($other, $i + max(0, -$longer));
        }

        return substr($word, $i + 1) === substr($other, $i + 1)
            || (substr($word, $i, 2) === strrev(substr($other, $i, 2)) && substr($word, $i + 2) === substr($other, $i + 2));
    }

    /** What closes the group that opens at `$open`: the last one up to `$to`, since a value has them too. */
    private function lastCloser(int $open, int $to): int
    {
        $at = strrpos(substr($this->text, $open + 1, max(0, $to - $open - 1)), self::CLOSER[$this->text[$open]]);

        return $at === false ? $to : $open + 1 + $at;
    }

    private function seek(string $mark, int $from): int
    {
        return DriverText::seek($this->text, [$mark], min($from, strlen($this->text)), $this->marks);
    }

    /** Where the next of the pattern is, or the end of the text. What was found is not looked for again. */
    private function next(string $pattern, int $from): int
    {
        if (($this->next[$pattern] ?? -1) < $from) {
            $this->next[$pattern] = $this->match($pattern, min($from, strlen($this->text)))[0][1] ?? strlen($this->text);
        }

        return $this->next[$pattern];
    }

    /** The end of what the pattern matches at `$at`, or `$at` when it doesn't. */
    private function after(string $pattern, int $at): int
    {
        $anchored = str_contains($pattern, '\G') ? $pattern : '/\G' . substr($pattern, 1);

        return $at + strlen($this->match($anchored, $at)[0][0] ?? '');
    }

    /**
     * The next match. A search that PHP did not finish hides the whole text.
     *
     * @return array<array{string, int}>|null
     */
    private function match(string $pattern, int $at): ?array
    {
        $found = preg_match($pattern, $this->text, $m, PREG_OFFSET_CAPTURE, $at);
        if ($found === false) {
            throw new Unfinished();
        }

        return $found === 1 ? $m : null;
    }
}
