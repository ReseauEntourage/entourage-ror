module Supervision
  # The health of the PostgreSQL database, read from its own statistics views (what
  # `heroku pg:diagnose` and `pg:outliers` read), for the super admin supervision pages
  # (Admin::SupervisionController#database).
  #
  # Read only, and cheap: only system views are read (no application table), each check
  # in its own savepoint. A check that can not be run (missing privilege, extension not
  # installed, old version) says so on its own line and does not break the others.
  #
  # The counters of pg_stat_* are cumulative since the last statistics reset (shown on the
  # page), they are not a measure of the last hours. Their raw values are kept in the result
  # (measures): Supervision::History turns them into what happened during each day. The text of the queries is masked
  # (literals replaced by ?) before being displayed: pg_stat_statements already
  # normalizes it, pg_stat_activity does not.
  class DatabaseDashboard
    CONNECTIONS_WARNING = 0.75
    CONNECTIONS_ERROR = 0.9
    CACHE_WARNING = 0.99
    CACHE_ERROR = 0.95
    LONG_QUERY = 60 # seconds
    VERY_LONG_QUERY = 300
    IDLE_IN_TRANSACTION = 60
    VERY_LONG_IDLE_IN_TRANSACTION = 600
    SEQUENCE_WARNING = 0.5
    SEQUENCE_ERROR = 0.8
    XID_WARNING = 1_000_000_000
    XID_ERROR = 1_500_000_000
    DEAD_TUPLES_RATIO = 0.2
    BIG_TABLE_ROWS = 100_000
    UNUSED_INDEX_MIN_BYTES = 1.megabyte
    SLOW_QUERIES = 15
    # a query called less than this is not a candidate for "slowest on average"
    MIN_CALLS = 20
    QUERY_LENGTH = 300

    Check = Struct.new(:key, :title, :state, :summary, :columns, :rows, :hint, keyword_init: true)
    # measures: raw numbers for Supervision::History (counters cumulative since stats_reset), those
    # of a check that failed are missing
    Result = Struct.new(:state, :checks, :slow_queries, :database, :measures, keyword_init: true)

    RANK = { unknown: 0, ok: 1, warning: 2, error: 3 }.freeze

    def self.call
      new.call
    end

    # literals replaced by ?
    def self.mask(query)
      query.to_s.gsub(/'(?:[^']|'')*'/, "'?'").gsub(/(?<![\w"$.])\d+(?:\.\d+)?(?![\w"])/, '?').squish.truncate(QUERY_LENGTH)
    end

    def call
      @measures = {}

      Guard.call do
        checks = [
          connections, cache_hit, long_running_queries, idle_in_transaction, blocking, sequences,
          transaction_ids, dead_tuples, seq_scans, unused_indexes, table_sizes, counters
        ]

        Result.new(
          state: checks.map(&:state).max_by { |state| RANK.fetch(state) },
          checks: checks,
          slow_queries: slow_queries,
          database: database,
          measures: @measures.merge(size_bytes: database['size_bytes'], stats_reset: database['stats_reset']).compact
        )
      end
    end

    private

    def rows(sql)
      ActiveRecord::Base.connection.select_all(sql).to_a
    end

    def value(sql)
      ActiveRecord::Base.connection.select_value(sql)
    end

    # runs a check in a savepoint: a failure only affects its own line
    def check(key, title, columns: [], hint: nil)
      ActiveRecord::Base.transaction(requires_new: true) do
        state, summary, lines = yield
        Check.new(key: key, title: title, state: state, summary: summary, columns: columns, rows: lines || [], hint: hint)
      end
    rescue ActiveRecord::StatementInvalid => e
      Check.new(key: key, title: title, state: :unknown, summary: "Vérification indisponible (#{e.cause.class.name.demodulize}).", columns: [], rows: [], hint: nil)
    end

    def database
      @database ||= rows(<<~SQL).first
        SELECT current_database() AS name,
               split_part(version(), ' ', 2) AS version,
               pg_database_size(current_database()) AS size_bytes,
               (SELECT stats_reset FROM pg_stat_database WHERE datname = current_database()) AS stats_reset
      SQL
    end

    def level(ratio, warning, error)
      return :error if ratio >= error
      return :warning if ratio >= warning

      :ok
    end

    def connections
      check(:connections, 'Connexions', columns: [[:state, 'État'], [:count, 'Connexions']]) do
        lines = rows(<<~SQL)
          SELECT coalesce(state, 'système') AS state, count(*) AS count
          FROM pg_stat_activity WHERE datname = current_database() GROUP BY 1 ORDER BY 2 DESC
        SQL
        used = lines.sum { |line| line['count'] }
        max = value('SHOW max_connections').to_i
        @measures[:connections] = used

        [level(used.to_f / max, CONNECTIONS_WARNING, CONNECTIONS_ERROR), "#{used} connexions sur #{max} autorisées (#{(used * 100.0 / max).round} %).", lines]
      end
    end

    # share of the reads served from memory, since the last reset
    def cache_hit
      check(:cache_hit, 'Cache (lectures servies depuis la mémoire)', columns: [[:name, 'Type'], [:rate, 'Taux']]) do
        blocks = rows(<<~SQL).first
          SELECT (SELECT sum(heap_blks_hit) FROM pg_statio_user_tables) AS table_hit,
                 (SELECT sum(heap_blks_read) FROM pg_statio_user_tables) AS table_read,
                 (SELECT sum(idx_blks_hit) FROM pg_statio_user_indexes) AS index_hit,
                 (SELECT sum(idx_blks_read) FROM pg_statio_user_indexes) AS index_read
        SQL
        blocks.each { |name, count| @measures[:"#{name}_blocks"] = count.to_f if count }
        table = hit_ratio(blocks['table_hit'], blocks['table_read'])
        index = hit_ratio(blocks['index_hit'], blocks['index_read'])
        rates = { 'Tables' => table, 'Index' => index }.compact

        next [:unknown, 'Pas encore de statistiques.', []] if rates.empty?

        worst = rates.values.min
        [level(1 - worst, 1 - CACHE_WARNING, 1 - CACHE_ERROR),
         "Tables #{percent(table)}, index #{percent(index)} (objectif : 99 % ou plus).",
         rates.map { |name, rate| { 'name' => name, 'rate' => percent(rate) } }]
      end
    end

    def hit_ratio(hit, read)
      total = hit.to_f + read.to_f
      total.zero? ? nil : hit.to_f / total
    end

    def percent(ratio)
      ratio ? "#{(ratio * 100).round(2)} %" : '—'
    end

    def activity(condition)
      rows(<<~SQL).each { |line| line['query'] = self.class.mask(line['query']) }
        SELECT pid, state, wait_event_type, application_name,
               round(extract(epoch FROM now() - query_start)::numeric) AS seconds,
               left(query, 1000) AS query
        FROM pg_stat_activity
        WHERE datname = current_database() AND pid <> pg_backend_pid() AND #{condition}
        ORDER BY query_start LIMIT 10
      SQL
    end

    def long_running_queries
      columns = [[:pid, 'Pid'], [:seconds, 'Durée (s)'], [:application_name, 'Application'], [:wait_event_type, 'Attente'], [:query, 'Requête']]
      check(:long_running, "Requêtes en cours depuis plus d'une minute", columns: columns) do
        lines = activity("state = 'active' AND now() - query_start > interval '#{LONG_QUERY} seconds'")
        slowest = lines.map { |line| line['seconds'].to_i }.max.to_i

        [lines.empty? ? :ok : (slowest >= VERY_LONG_QUERY ? :error : :warning), lines.empty? ? 'Aucune.' : "#{lines.size} requête(s), la plus longue depuis #{slowest} s.", lines]
      end
    end

    def idle_in_transaction
      columns = [[:pid, 'Pid'], [:seconds, 'Depuis (s)'], [:application_name, 'Application'], [:query, 'Dernière requête']]
      check(:idle_in_transaction, 'Transactions ouvertes sans activité', columns: columns,
            hint: 'Une transaction restée ouverte retient des verrous et empêche le nettoyage des lignes mortes (vacuum).') do
        lines = activity("state = 'idle in transaction' AND now() - state_change > interval '#{IDLE_IN_TRANSACTION} seconds'")
        longest = lines.map { |line| line['seconds'].to_i }.max.to_i

        [lines.empty? ? :ok : (longest >= VERY_LONG_IDLE_IN_TRANSACTION ? :error : :warning), lines.empty? ? 'Aucune.' : "#{lines.size} transaction(s), la plus ancienne depuis #{longest} s.", lines]
      end
    end

    def blocking
      columns = [[:pid, 'Pid bloqué'], [:blocked_by, 'Bloqué par (pid)'], [:seconds, 'Depuis (s)'], [:query, 'Requête en attente']]
      check(:blocking, 'Requêtes bloquées par un verrou', columns: columns) do
        lines = rows(<<~SQL).each { |line| line['query'] = self.class.mask(line['query']) }
          SELECT pid, array_to_string(pg_blocking_pids(pid), ', ') AS blocked_by,
                 round(extract(epoch FROM now() - query_start)::numeric) AS seconds, left(query, 1000) AS query
          FROM pg_stat_activity
          WHERE datname = current_database() AND cardinality(pg_blocking_pids(pid)) > 0
          ORDER BY query_start LIMIT 10
        SQL
        longest = lines.map { |line| line['seconds'].to_i }.max.to_i

        [lines.empty? ? :ok : (longest >= LONG_QUERY ? :error : :warning), lines.empty? ? 'Aucune.' : "#{lines.size} requête(s) en attente, la plus ancienne depuis #{longest} s.", lines]
      end
    end

    # a primary key of type integer stops at 2 147 483 647: inserts then fail
    def sequences
      columns = [[:name, 'Séquence'], [:last_value, 'Dernière valeur'], [:max_value, 'Maximum'], [:used, 'Utilisé']]
      check(:sequences, "Séquences d'identifiants proches de leur limite", columns: columns,
            hint: "Au-delà de 100 %, plus aucune ligne ne peut être créée dans la table : il faut passer la colonne en bigint avant.") do
        lines = rows(<<~SQL)
          SELECT sequencename AS name, last_value, max_value, round(100.0 * last_value / max_value, 1) AS used
          FROM pg_sequences
          WHERE last_value IS NOT NULL AND 1.0 * last_value / max_value >= #{SEQUENCE_WARNING / 2.0}
          ORDER BY last_value::float / max_value DESC LIMIT 10
        SQL
        highest = lines.map { |line| line['used'].to_f }.max.to_f / 100

        [lines.empty? ? :ok : level(highest, SEQUENCE_WARNING, SEQUENCE_ERROR), lines.empty? ? 'Aucune séquence au-delà de 25 %.' : "La plus avancée est utilisée à #{(highest * 100).round(1)} %.", lines]
      end
    end

    def transaction_ids
      check(:transaction_ids, 'Âge des transactions (risque de bouclage)', columns: [[:age, 'Âge max'], [:limit, 'Limite']],
            hint: "Le nettoyage automatique (autovacuum) doit le garder bien en dessous de 2 milliards : au-delà, la base se bloque en écriture.") do
        age = value('SELECT age(datfrozenxid) FROM pg_database WHERE datname = current_database()').to_i
        @measures[:xid_age] = age

        [age >= XID_ERROR ? :error : (age >= XID_WARNING ? :warning : :ok), "Âge de #{age.to_s.reverse.scan(/\d{1,3}/).join(' ').reverse} transactions sur 2 milliards.", [{ 'age' => age, 'limit' => 2_000_000_000 }]]
      end
    end

    def dead_tuples
      columns = [[:name, 'Table'], [:live, 'Lignes'], [:dead, 'Lignes mortes'], [:ratio, 'Part'], [:last_autovacuum, 'Dernier autovacuum']]
      check(:dead_tuples, 'Lignes mortes (à nettoyer)', columns: columns) do
        lines = rows(<<~SQL)
          SELECT relname AS name, n_live_tup AS live, n_dead_tup AS dead,
                 round(100.0 * n_dead_tup / nullif(n_live_tup + n_dead_tup, 0), 1) AS ratio,
                 coalesce(last_autovacuum, last_vacuum) AS last_autovacuum
          FROM pg_stat_user_tables WHERE n_dead_tup > 10000
          ORDER BY n_dead_tup DESC LIMIT 10
        SQL
        worst = lines.map { |line| line['ratio'].to_f / 100 }.max.to_f

        [worst >= DEAD_TUPLES_RATIO ? :warning : :ok, lines.empty? ? 'Aucune table avec plus de 10 000 lignes mortes.' : "#{lines.size} table(s) avec plus de 10 000 lignes mortes, jusqu'à #{(worst * 100).round} % du contenu.", lines]
      end
    end

    def seq_scans
      columns = [[:name, 'Table'], [:rows, 'Lignes'], [:seq_scan, 'Lectures complètes'], [:idx_scan, 'Lectures par index'], [:seq_tup_read, 'Lignes lues (complètes)']]
      check(:seq_scans, 'Tables lues en entier plutôt que par index', columns: columns,
            hint: "Souvent le signe d'un index manquant sur une grande table. Les compteurs cumulent depuis la dernière remise à zéro.") do
        lines = rows(<<~SQL)
          SELECT relname AS name, n_live_tup AS rows, seq_scan, coalesce(idx_scan, 0) AS idx_scan, seq_tup_read
          FROM pg_stat_user_tables
          WHERE n_live_tup >= #{BIG_TABLE_ROWS} AND seq_scan > 1000 AND seq_scan > coalesce(idx_scan, 0)
          ORDER BY seq_tup_read DESC LIMIT 10
        SQL

        [lines.empty? ? :ok : :warning, lines.empty? ? 'Aucune grande table lue majoritairement en entier.' : "#{lines.size} grande(s) table(s) lues plus souvent en entier que par index.", lines]
      end
    end

    def unused_indexes
      columns = [[:table, 'Table'], [:index, 'Index'], [:size, 'Taille']]
      check(:unused_indexes, 'Index jamais utilisés', columns: columns,
            hint: "Ils ralentissent les écritures et occupent de la place. Vérifier avant de supprimer : ils peuvent servir à un traitement rare (mensuel) ou datent d'après la dernière remise à zéro.") do
        lines = rows(<<~SQL)
          SELECT s.relname AS table, s.indexrelname AS index, pg_relation_size(s.indexrelid) AS bytes
          FROM pg_stat_user_indexes s JOIN pg_index i ON i.indexrelid = s.indexrelid
          WHERE s.idx_scan = 0 AND NOT i.indisunique AND NOT i.indisprimary AND pg_relation_size(s.indexrelid) >= #{UNUSED_INDEX_MIN_BYTES.to_i}
          ORDER BY bytes DESC LIMIT 10
        SQL
        lines.each { |line| line['size'] = ActiveSupport::NumberHelper.number_to_human_size(line['bytes']) }

        [:ok, lines.empty? ? 'Aucun index de plus de 1 Mo inutilisé.' : "#{lines.size} index de plus de 1 Mo jamais utilisés (les plus gros).", lines]
      end
    end

    def table_sizes
      columns = [[:name, 'Table'], [:rows, 'Lignes (estimées)'], [:total, 'Taille totale'], [:indexes, 'dont index']]
      check(:table_sizes, 'Plus grosses tables', columns: columns) do
        lines = rows(<<~SQL)
          SELECT relname AS name, n_live_tup AS rows, pg_total_relation_size(relid) AS total_bytes, pg_indexes_size(relid) AS index_bytes
          FROM pg_stat_user_tables ORDER BY pg_total_relation_size(relid) DESC LIMIT 10
        SQL
        lines.each do |line|
          line['total'] = ActiveSupport::NumberHelper.number_to_human_size(line['total_bytes'])
          line['indexes'] = ActiveSupport::NumberHelper.number_to_human_size(line['index_bytes'])
        end

        [:ok, "La base occupe #{ActiveSupport::NumberHelper.number_to_human_size(database['size_bytes'])}.", lines]
      end
    end

    def counters
      columns = [[:name, 'Compteur'], [:value, 'Valeur']]
      check(:counters, 'Compteurs de la base', columns: columns,
            hint: "Cumulés depuis la dernière remise à zéro des statistiques. Des fichiers temporaires nombreux signalent des requêtes qui débordent sur le disque.") do
        row = rows(<<~SQL).first
          SELECT xact_commit, xact_rollback, deadlocks, temp_files, temp_bytes, conflicts
          FROM pg_stat_database WHERE datname = current_database()
        SQL
        @measures.merge!(row.slice('xact_commit', 'deadlocks', 'temp_files').transform_keys(&:to_sym).transform_values(&:to_i))

        lines = [
          ['Transactions validées', row['xact_commit']],
          ['Transactions annulées', row['xact_rollback']],
          ['Interblocages (deadlocks)', row['deadlocks']],
          ['Fichiers temporaires', row['temp_files']],
          ['Volume des fichiers temporaires', ActiveSupport::NumberHelper.number_to_human_size(row['temp_bytes'])]
        ].map { |name, val| { 'name' => name, 'value' => val } }

        [row['deadlocks'].to_i.positive? ? :warning : :ok, "#{row['deadlocks']} interblocage(s) depuis la remise à zéro.", lines]
      end
    end

    # the queries that took the most time overall, and the slowest on average, since the
    # last reset of pg_stat_statements
    def slow_queries
      ActiveRecord::Base.transaction(requires_new: true) do
        unless value("SELECT 1 FROM pg_extension WHERE extname = 'pg_stat_statements'")
          next({ available: false, message: "L'extension pg_stat_statements n'est pas activée sur cette base : sans elle, Postgres ne garde pas la trace des requêtes lentes. (CREATE EXTENSION IF NOT EXISTS pg_stat_statements, à faire par l'équipe technique.)" })
        end

        { available: true, by_total: statements('total_exec_time DESC', ''), by_mean: statements('mean_exec_time DESC', "AND calls >= #{MIN_CALLS}") }
      end
    rescue ActiveRecord::StatementInvalid => e
      { available: false, message: "pg_stat_statements n'est pas lisible (#{e.cause.class.name.demodulize})." }
    end

    def statements(order, condition)
      rows(<<~SQL).each { |line| line['query'] = self.class.mask(line['query']) }
        SELECT query, calls, round(total_exec_time::numeric) AS total_ms, round(mean_exec_time::numeric, 1) AS mean_ms,
               round(max_exec_time::numeric) AS max_ms, rows,
               round((100 * total_exec_time / (SELECT sum(total_exec_time) FROM pg_stat_statements WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())))::numeric, 1) AS share
        FROM pg_stat_statements
        WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
          AND query NOT LIKE '%pg_stat_%' AND query NOT LIKE 'SET %' #{condition}
        ORDER BY #{order} LIMIT #{SLOW_QUERIES}
      SQL
    end
  end
end
