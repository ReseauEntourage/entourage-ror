require 'rails_helper'

# runs against the real (test) database: it only reads the statistics views
describe Supervision::DatabaseDashboard do
  subject(:result) { described_class.call }

  def check(key)
    result.checks.find { |c| c.key == key }
  end

  it 'runs every check and describes the database' do
    expect(result.checks.map(&:key)).to eq %i(connections cache_hit long_running idle_in_transaction blocking sequences transaction_ids dead_tuples seq_scans unused_indexes table_sizes counters)
    expect(result.checks.map(&:state)).to all(be_in(%i(ok warning error unknown)))
    expect(result.database).to include('name' => ActiveRecord::Base.connection.current_database)
    expect(result.database['version']).to match(/\A\d+/)
  end

  it 'counts the connections against the limit' do
    expect(check(:connections).state).to eq :ok
    expect(check(:connections).summary).to match(/connexions sur \d+ autorisées/)
  end

  it 'finds nothing long running, blocked or idle in the test database' do
    expect(check(:long_running).state).to eq :ok
    expect(check(:blocking).state).to eq :ok
    expect(check(:idle_in_transaction).state).to eq :ok
  end

  it 'lists the biggest tables' do
    expect(check(:table_sizes).rows).not_to be_empty
    expect(check(:table_sizes).rows.first).to include('name', 'total')
  end

  it 'finds the sequences close to their limit' do
    ActiveRecord::Base.connection.execute('CREATE SEQUENCE supervision_spec_seq AS integer MAXVALUE 100')
    ActiveRecord::Base.connection.execute("SELECT setval('supervision_spec_seq', 90)")

    sequences = check(:sequences)

    expect(sequences.state).to eq :error
    expect(sequences.rows.first).to include('name' => 'supervision_spec_seq', 'used' => 90)
  end

  it 'only affects its own line when a check can not run' do
    allow_any_instance_of(described_class).to receive(:rows).and_wrap_original do |original, sql|
      raise ActiveRecord::StatementInvalid, 'permission denied' if sql.include?('pg_sequences')

      original.call(sql)
    end

    expect(check(:sequences)).to have_attributes(state: :unknown)
    expect(check(:sequences).summary).to include('indisponible')
    expect(check(:connections).state).to eq :ok
    expect(result.state).to be_in(%i(ok warning error))
  end

  describe 'slow queries' do
    it 'says why when pg_stat_statements is not there, or lists the queries' do
      slow = result.slow_queries

      if slow[:available]
        expect(slow[:by_total]).to be_an(Array)
      else
        expect(slow[:message]).to include('pg_stat_statements')
      end
    end

    it 'says so when the extension is not installed' do
      allow_any_instance_of(described_class).to receive(:value).and_wrap_original do |original, sql|
        sql.include?('pg_extension') ? nil : original.call(sql)
      end

      expect(result.slow_queries).to include(available: false)
      expect(result.slow_queries[:message]).to include('CREATE EXTENSION')
    end
  end

  describe '.mask' do
    it 'hides the values written in a query' do
      masked = described_class.mask("SELECT * FROM users WHERE email = 'jean@example.org' AND phone = '+33612345678' AND id = 42 AND name = 'O''Brien' LIMIT 50")

      expect(masked).to eq "SELECT * FROM users WHERE email = '?' AND phone = '?' AND id = ? AND name = '?' LIMIT ?"
    end

    it 'keeps the identifiers and the placeholders' do
      expect(described_class.mask('SELECT "t1"."id" FROM table2 t1 WHERE t1.a = $1 AND b = $2')).to eq 'SELECT "t1"."id" FROM table2 t1 WHERE t1.a = $1 AND b = $2'
    end

    it 'truncates' do
      expect(described_class.mask('SELECT ' + 'a, ' * 500).length).to be <= described_class::QUERY_LENGTH
    end
  end
end
