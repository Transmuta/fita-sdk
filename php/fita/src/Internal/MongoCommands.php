<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The commands of MongoDB, in lowercase, as in `contract/driver_text.json`. A word that is in none of these lists is not
 * a command: it is what somebody sent.
 *
 * @internal
 */
final class MongoCommands
{
    /** The commands of MongoDB whose first field has the name of the collection: `{"find":"users"}`. */
    public const ON_COLLECTION = 'aggregate collmod collstats compact count create createindexes delete distinct drop dropindexes find '
        . 'findandmodify insert listindexes mapreduce reindex update validate';

    /** Its other ones, and the names its drivers give to an operation. */
    public const OTHERS = 'aborttransaction authenticate buildinfo bulkwrite committransaction connectionstatus countdocuments '
        . 'createcollection createindex createuser currentop dbstats deletemany deleteone dropcollection '
        . 'dropdatabase dropindex endsessions estimateddocumentcount explain findone findoneanddelete '
        . 'findoneandreplace findoneandupdate getmore getparameter hello hostinfo insertmany insertone ismaster '
        . 'killcursors killop listcollections listdatabases ping remove renamecollection replaceone runcommand '
        . 'rungetmore saslcontinue saslstart save serverstatus startsession updatemany updateone usersinfo watch';

    /** @var array<string, bool>|null each command, and whether it is on a collection */
    private static ?array $all = null;

    public static function isOne(string $word): bool
    {
        return isset(self::all()[strtolower($word)]);
    }

    public static function isOnCollection(string $word): bool
    {
        return self::all()[strtolower($word)] ?? false;
    }

    /** @return array<string, bool> */
    private static function all(): array
    {
        return self::$all ??= array_fill_keys(explode(' ', self::ON_COLLECTION), true) + array_fill_keys(explode(' ', self::OTHERS), false);
    }
}
