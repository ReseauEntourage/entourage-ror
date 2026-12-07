require 'rails_helper'

# « Push hebdomadaire », « Respect du refus et de la désinscription », « Plafonds par canal » (6.1, 6.2)
RSpec.describe NextSteps::Notifications::Push do
  let(:user) { create(:public_user) }
  let(:event) { create(:outing, title: 'Pique-nique') }
  let(:resources) { create_list(:resource, 3) }

  def item kind, target = nil, target_ids: []
    NextSteps::Notifications::Item.new(kind: kind, target: target, target_ids: target_ids)
  end

  def device!
    create(:user_application, user: user, device_family: UserApplication::ANDROID)
  end

  def outing_pushes_off!
    NotificationPermission.create!(user: user, permissions: { 'outing' => false, 'neighborhood' => false, 'action' => false })
    user.reload
  end

  def sent_extras
    extras = []
    allow(NotificationJob).to receive(:perform_later) { |*args| extras << args[5] }
    yield
    extras
  end

  describe '.allowed?' do
    it 'is false without any device' do
      expect(described_class.allowed?(user, item('outing', event))).to be false
    end

    it 'is false for an event when event notifications are turned off' do
      device!
      outing_pushes_off!

      expect(described_class.allowed?(user, item('outing', event))).to be false
    end

    it 'is true for a reading path with the same settings: no setting covers it' do
      device!
      outing_pushes_off!

      expect(described_class.allowed?(user, item('content_path', target_ids: resources.map(&:id)))).to be true
    end

    it 'is false for a blocked user' do
      device!
      user.update_column(:validation_status, 'blocked')

      expect(described_class.allowed?(user.reload, item('outing', event))).to be false
    end
  end

  describe '.deliver' do
    before { device! }

    it 'sends the title and the body of the suggestion' do
      expect(NotificationJob).to receive(:perform_later) do |sender, object, content, *_|
        expect(sender).to be_nil
        expect(object).to eq('Un événement près de chez vous')
        expect(content).to start_with('Pique-nique, ')
      end

      expect(described_class.deliver(user, item('outing', event))).to be true
    end

    it 'sends for an event the extra of the current pushes for the same target, and nothing more' do
      extras = sent_extras { described_class.deliver(user, item('outing', event)) }

      expect(extras).to eq([PushNotificationLinker.get(event).slice(:instance, :instance_id)])
      expect(extras.first).to eq(instance: 'outing', instance_id: event.id)
    end

    it 'sends a reading path as "resources", with its first reading, and a lieu solidaire as "pois"' do
      poi = create(:poi)

      expect(sent_extras { described_class.deliver(user, item('content_path', target_ids: resources.map(&:id))) })
        .to eq([{ instance: 'resources', instance_id: resources.first.id }])
      expect(sent_extras { described_class.deliver(user, item('poi', poi)) })
        .to eq([{ instance: 'pois', instance_id: poi.id }])
    end

    it 'sends the Bonnes ondes and the volunteer gesture without any target' do
      expect(sent_extras { described_class.deliver(user, item('smalltalk')) }).to eq([{}])
    end

    it 'keeps a "%" of a title as it is' do
      action = create(:contribution, title: 'Vêtements à -50% pour la rentrée')

      expect(NotificationJob).to receive(:perform_later) { |_, _, content, *_| expect(content).to start_with('Vêtements à -50% pour la rentrée') }

      described_class.deliver(user, item('action', action))
    end

    it 'sends nothing once the target is gone' do
      expect(NotificationJob).not_to receive(:perform_later)

      expect(described_class.deliver(user, item('outing', nil))).to be false
    end

    # 6.2: the other notifications of the app do not count in the cap
    it 'goes out the same week as a message push' do
      group = create(:neighborhood, participants: [user])

      extras = sent_extras do
        PushNotificationService.new.send_notification('Alice', PushNotificationTrigger::I18nStruct.new(text: 'Alice'), PushNotificationTrigger::I18nStruct.new(text: 'Bonjour'), [user], 'neighborhood', group.id, { instance: 'neighborhood', instance_id: group.id })
        described_class.deliver(user, item('outing', event))
      end

      expect(extras.size).to eq(2)
    end
  end
end
