require 'rails_helper'

describe MatchingServices::PendingProcessor do
  let(:paris) { { latitude: 48.86, longitude: 2.35 } }
  let(:user) { create(:ask_for_help_user) }
  let(:helper) { create(:offer_help_user) }

  let!(:action) { create(:solicitation, user: user, title: 'Besoin d\'un manteau chaud', section_list: ['clothes'], **paris) }
  let!(:coat) { create(:contribution, user: helper, title: 'Je donne un manteau chaud', section_list: ['clothes'], latitude: 48.865, longitude: 2.355) }

  def request_for(instance, status: 'pending')
    create(:openai_request, instance: instance, instance_class: instance.class.name, module_type: 'matching').tap do |request|
      request.update_columns(status: status)
    end
  end

  subject(:result) { described_class.new.call }

  it 'matches the entraides that wait and records the result' do
    request = request_for(action)

    expect(result).to have_attributes(matched: 1, skipped: 0, failed: 0, remaining: 0)
    expect(request.reload.status).to eq 'success'
    expect(Matching.where(instance: action).pluck(:match_id)).to eq [coat.id]
  end

  it 'embeds what it matches' do
    request_for(action)

    expect { result }.to change(Embedding, :count).from(0).to(2)
  end

  it 'does not load the model when nothing waits' do
    request_for(action, status: 'success')

    expect(EmbeddingServices::Model).not_to receive(:warm_up)
    expect(result).to have_attributes(matched: 0, remaining: 0)
  end

  context 'with the catalogue' do
    let!(:poi) { create(:poi, name: 'Laverie solidaire') }

    it 'embeds it once the entraides are done, when the matching is on' do
      allow(MatchingServices::Policy).to receive(:enabled?).and_return(true)
      request_for(action)

      expect(result).to have_attributes(matched: 1, catalog_embedded: 1, catalog_remaining: 0)
      expect(Embedding.where(embeddable_type: 'Poi').count).to eq(1)
    end

    it 'loads the model for the catalogue alone when nothing waits' do
      allow(MatchingServices::Policy).to receive(:enabled?).and_return(true)

      expect(EmbeddingServices::Model).to receive(:warm_up).and_call_original
      expect(result).to have_attributes(matched: 0, catalog_embedded: 1)
    end

    it 'does not load the model when everything is embedded' do
      allow(MatchingServices::Policy).to receive(:enabled?).and_return(true)
      described_class.new.call

      expect(EmbeddingServices::Model).not_to receive(:warm_up)
      expect(result).to have_attributes(matched: 0, catalog_embedded: nil)
    end

    it 'leaves it alone while the matching is off' do
      expect(EmbeddingServices::Model).not_to receive(:warm_up)
      expect(result).to have_attributes(catalog_embedded: nil)
      expect(Embedding.count).to eq(0)
    end
  end

  it 'leaves alone what is already done' do
    request = request_for(action, status: 'error')

    expect { result }.not_to change { request.reload.attributes }
  end

  it 'does not match a closed entraide' do
    request = request_for(action)
    action.update_columns(status: 'closed')

    expect(result).to have_attributes(matched: 0, skipped: 1)
    expect(request.reload.status).to eq 'success'
    expect(request.error).to eq 'Not matched: Entraide closed'
    expect(Matching.where(instance: action)).to be_empty
    expect(Embedding.count).to eq 0
  end

  it 'does not match an entraide older than 30 days' do
    request = request_for(action)
    action.update_columns(created_at: 31.days.ago)

    expect(result).to have_attributes(skipped: 1)
    expect(request.reload.error).to eq 'Not matched: Entraide older than 30 days'
  end

  it 'does not match a deleted entraide' do
    request = request_for(action)
    Entourage.unscoped.where(id: action.id).delete_all

    expect(result).to have_attributes(skipped: 1)
    expect(request.reload.error).to eq 'Not matched: Entraide deleted'
  end

  it 'counts the failures, and keeps going' do
    other = create(:solicitation, user: user, title: 'Besoin de chaussures', **paris)
    request_for(action)
    request_for(other)
    allow_any_instance_of(MatchingServices::Performer).to receive(:perform) do |performer|
      performer.openai_request.update_columns(status: performer.instance == action ? 'error' : 'success')
    end

    expect(result).to have_attributes(matched: 1, failed: 1)
  end

  it 'queues again an entraide edited while it was matched' do
    request = request_for(action)
    allow_any_instance_of(MatchingServices::Performer).to receive(:perform) do |performer|
      performer.openai_request.update_columns(status: 'success')
      Entourage.unscoped.where(id: action.id).update_all(title: 'Besoin de chaussures')
    end

    expect(result).to have_attributes(matched: 1, requeued: 1, remaining: 1)
    expect(request.reload).to be_pending
  end

  it 'stops after too many failures in a row, the others wait for the next run' do
    stub_const("#{described_class}::MAX_CONSECUTIVE_FAILURES", 2)
    3.times { |i| request_for(create(:solicitation, user: user, title: "Besoin numéro #{i}", **paris)) }
    allow_any_instance_of(MatchingServices::Performer).to receive(:perform) do |performer|
      performer.openai_request.update_columns(status: 'error')
    end

    expect(result).to have_attributes(failed: 2, remaining: 1)
  end

  it 'processes at most the limit, the oldest first' do
    older = request_for(action)
    older.update_columns(updated_at: 2.hours.ago)
    newer = request_for(create(:solicitation, user: user, title: 'Besoin de chaussures', **paris))

    result = described_class.new(limit: 1).call

    expect(result).to have_attributes(matched: 1, remaining: 1)
    expect(older.reload.status).to eq 'success'
    expect(newer.reload).to be_pending
  end

  it 'stops starting entraides after the maximum runtime' do
    request_for(action)

    result = described_class.new(max_runtime: -1.second).call

    expect(result).to have_attributes(matched: 0, remaining: 1)
  end

  it 'fails before touching any request when the model cannot be loaded' do
    request = request_for(action)
    allow(EmbeddingServices::Model).to receive(:warm_up).and_raise(EmbeddingServices::ModelFiles::MissingFile, 'no model')

    expect { result }.to raise_error(EmbeddingServices::ModelFiles::MissingFile)
    expect(request.reload).to be_pending
  end

  it 'does not run twice at the same time' do
    request_for(action)
    other_connection = ActiveRecord::Base.connection_pool.checkout
    other_connection.select_value("SELECT pg_try_advisory_lock(#{described_class::LOCK_KEY})")

    expect(result.already_running).to be true
    expect(result.to_s).to eq 'already running'
  ensure
    other_connection&.execute("SELECT pg_advisory_unlock(#{described_class::LOCK_KEY})")
    ActiveRecord::Base.connection_pool.checkin(other_connection) if other_connection
  end

  describe 'the alerts about a new content' do
    def with_alerts mode
      with_env('SEMANTIC_ALERTS_MODE' => mode, 'SEMANTIC_MATCHING_ENABLED' => 'true') { yield }
    end

    it 'does nothing while the mode is off (default)' do
      with_env('SEMANTIC_MATCHING_ENABLED' => 'true') do
        expect(ContentAlerts::Proposer).not_to receive(:new)

        expect(result.alerts).to be_nil
      end
    end

    it 'proposes then sends, and reports the totals' do
      with_alerts('moderated') do
        expect(result.alerts).to match(/mode=moderated proposer\(pairs=\d+ .*\) sender\(sent=0 skipped=0 waiting=0 expired=0\)/)
        expect(result.to_s).to include('alerts[mode=moderated')
      end
    end

    it 'writes nothing and sends nothing in dry run' do
      with_alerts('dry_run') do
        expect(ContentAlerts::Sender).not_to receive(:new)

        expect(result.alerts).to include('dry_run=true')
        expect(ContentAlert.count).to eq(0)
      end
    end

    it 'runs without loading the model when nothing is left to embed' do
      with_alerts('moderated') do
        described_class.new.call

        expect(EmbeddingServices::Model).not_to receive(:warm_up)
        expect(described_class.new.call.alerts).to be_present
      end
    end

    it 'never fails the run, and says so' do
      with_alerts('moderated') do
        allow(ContentAlerts::Proposer).to receive(:new).and_raise(StandardError, 'boom')
        allow(Sentry).to receive(:capture_exception)

        expect(result.alerts).to eq('failed=StandardError')
        expect(result).to have_attributes(failed: 0)
      end
    end
  end
end
