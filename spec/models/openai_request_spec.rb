require 'rails_helper'

describe OpenaiRequest do
  describe '#run' do
    it 'queues a matching for the next run of semantic_matching:process_pending, without any job' do
      action = create(:solicitation)

      expect(OpenaiRequestJob).not_to receive(:perform_later)
      request = create(:openai_request, instance: action, instance_class: 'Solicitation', module_type: 'matching')

      expect(request.reload).to be_pending
      expect(described_class.pending_matching).to eq [request]
    end

    it 'still sends the other modules to OpenAI' do
      expect(OpenaiRequestJob).to receive(:perform_later)

      create(:openai_request, module_type: 'offense')
    end
  end

  describe '#mark_pending' do
    it 'forgets the previous result' do
      request = create(:openai_request, module_type: 'offense')
      request.update_columns(status: 'error', error: 'boom', run_ends_at: Time.current)

      request.mark_pending

      expect(request.reload).to have_attributes(status: 'pending', error: nil, run_ends_at: nil)
    end
  end
end
