(* Keyword and builtin-function vocabularies offered by SQL completion, per
   dialect. Curated rather than exhaustive: the words people type in notes,
   in their canonical upper-case spelling (clients match case-insensitively).
   Every list is sorted. *)

let ansi_keywords =
  [
    "ADD";
    "ALL";
    "ALTER";
    "AND";
    "ANALYZE";
    "AS";
    "ASC";
    "BEGIN";
    "BETWEEN";
    "BY";
    "CASCADE";
    "CASE";
    "CAST";
    "CHECK";
    "COLUMN";
    "COMMIT";
    "CONSTRAINT";
    "CREATE";
    "CROSS";
    "DEFAULT";
    "DELETE";
    "DESC";
    "DISTINCT";
    "DROP";
    "ELSE";
    "END";
    "EXCEPT";
    "EXISTS";
    "EXPLAIN";
    "FALSE";
    "FOREIGN";
    "FROM";
    "FULL";
    "GROUP";
    "HAVING";
    "IF";
    "IN";
    "INDEX";
    "INNER";
    "INSERT";
    "INTERSECT";
    "INTO";
    "IS";
    "JOIN";
    "KEY";
    "LEFT";
    "LIKE";
    "LIMIT";
    "NOT";
    "NULL";
    "OFFSET";
    "ON";
    "OR";
    "ORDER";
    "OUTER";
    "PRIMARY";
    "REFERENCES";
    "RIGHT";
    "ROLLBACK";
    "SELECT";
    "SET";
    "TABLE";
    "THEN";
    "TRUE";
    "UNION";
    "UNIQUE";
    "UPDATE";
    "USING";
    "VALUES";
    "VIEW";
    "WHEN";
    "WHERE";
    "WITH";
  ]

let postgres_keywords = [ "ILIKE"; "MATERIALIZED"; "RECURSIVE"; "RETURNING" ]
let mysql_keywords = [ "IGNORE"; "REPLACE"; "STRAIGHT_JOIN" ]
let sqlite_keywords = [ "AUTOINCREMENT"; "GLOB"; "PRAGMA"; "VACUUM" ]

(* aggregates and scalar helpers every supported engine understands, for
   generic SQL *)
let generic_functions =
  [
    "ABS";
    "AVG";
    "COALESCE";
    "COUNT";
    "LENGTH";
    "LOWER";
    "MAX";
    "MIN";
    "NULLIF";
    "REPLACE";
    "ROUND";
    "SUM";
    "TRIM";
    "UPPER";
  ]

let postgres_functions =
  [
    "ABS";
    "AVG";
    "CASE";
    "COALESCE";
    "COUNT";
    "CURRENT_DATE";
    "CURRENT_TIMESTAMP";
    "DATE_PART";
    "DATE_TRUNC";
    "EXTRACT";
    "GENERATE_SERIES";
    "GREATEST";
    "INITCAP";
    "JSONB_BUILD_OBJECT";
    "JSONB_EACH";
    "JSONB_EXTRACT_PATH";
    "LEAST";
    "LENGTH";
    "LOWER";
    "MAX";
    "MIN";
    "NOW";
    "NULLIF";
    "POSITION";
    "REGEXP_REPLACE";
    "REPLACE";
    "ROUND";
    "ROW_NUMBER";
    "STRING_AGG";
    "SUBSTRING";
    "SUM";
    "TO_CHAR";
    "TO_DATE";
    "TO_TIMESTAMP";
    "TRIM";
    "UPPER";
  ]

let mysql_functions =
  [
    "ABS";
    "AVG";
    "CONCAT";
    "CONCAT_WS";
    "COUNT";
    "CURDATE";
    "CURRENT_DATE";
    "CURRENT_TIMESTAMP";
    "DATE_ADD";
    "DATE_FORMAT";
    "DATE_SUB";
    "DAY";
    "EXTRACT";
    "GREATEST";
    "GROUP_CONCAT";
    "HOUR";
    "IF";
    "IFNULL";
    "JSON_EXTRACT";
    "JSON_OBJECT";
    "LEAST";
    "LENGTH";
    "LOWER";
    "MAX";
    "MIN";
    "MONTH";
    "NOW";
    "NULLIF";
    "REPLACE";
    "ROUND";
    "ROW_NUMBER";
    "SUBSTRING";
    "SUM";
    "TIMESTAMP";
    "TRIM";
    "UPPER";
    "YEAR";
  ]

let sqlite_functions =
  [
    "ABS";
    "AVG";
    "CASE";
    "COALESCE";
    "COUNT";
    "DATE";
    "DATETIME";
    "GROUP_CONCAT";
    "IFNULL";
    "JSON_EXTRACT";
    "JULIANDAY";
    "LENGTH";
    "LIKELY";
    "LOWER";
    "MAX";
    "MIN";
    "NULLIF";
    "PRINTF";
    "RANDOM";
    "REPLACE";
    "ROUND";
    "STRFTIME";
    "SUBSTR";
    "SUM";
    "TIME";
    "TRIM";
    "TYPEOF";
    "UNLIKELY";
    "UPPER";
  ]

let keywords (d : Sql.dialect) =
  ansi_keywords
  @
  match d with
  | Postgres -> postgres_keywords
  | Mysql -> mysql_keywords
  | Sqlite -> sqlite_keywords
  | Generic -> []

let functions (d : Sql.dialect) =
  match d with
  | Postgres -> postgres_functions
  | Mysql -> mysql_functions
  | Sqlite -> sqlite_functions
  | Generic -> generic_functions

(* words that can follow a table name without being its alias
   ([FROM users WHERE], [JOIN orders ON], [FROM a NATURAL JOIN b]) *)
let clause_words =
  [
    "CROSS";
    "EXCEPT";
    "FETCH";
    "FOR";
    "FULL";
    "GROUP";
    "HAVING";
    "INNER";
    "INTERSECT";
    "JOIN";
    "LATERAL";
    "LEFT";
    "LIMIT";
    "NATURAL";
    "OFFSET";
    "ON";
    "ORDER";
    "OUTER";
    "RETURNING";
    "RIGHT";
    "SET";
    "STRAIGHT_JOIN";
    "UNION";
    "USING";
    "VALUES";
    "WHERE";
    "WINDOW";
  ]

(** [true] when [word] (any case) is reserved enough that it can never be a
    table alias *)
let is_reserved word =
  let w = String.uppercase_ascii word in
  List.mem w clause_words || List.mem w ansi_keywords
  || List.mem w postgres_keywords
  || List.mem w mysql_keywords || List.mem w sqlite_keywords
