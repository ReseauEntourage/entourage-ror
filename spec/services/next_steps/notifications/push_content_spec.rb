require 'rails_helper'

# « Contenu des envois » (4.2): one title and one body per type of suggestion
RSpec.describe NextSteps::Notifications::PushContent do
  let(:user) { create(:public_user) }
  let(:paris) { { latitude: 48.8566, longitude: 2.3522 } }
  let(:saturday) { Time.find_zone('Europe/Paris').parse('2026-12-05 15:00') }

  before do
    address = create(:address, user: user, postal_code: '75001', **paris)
    user.update_column(:address_id, address.id)
    user.reload
  end

  def item kind, target = nil, target_ids: []
    NextSteps::Notifications::Item.new(kind: kind, target: target, target_ids: target_ids, reason_codes: [])
  end

  def content kind, target = nil, **options
    described_class.new(user, item(kind, target, **options))
  end

  it 'announces an event near the user with its title, day and hour' do
    event = create(:outing, title: 'Pique-nique', metadata: { starts_at: saturday }, **paris)

    expect([content('outing', event).title, content('outing', event).body])
      .to eq(['Un événement près de chez vous', 'Pique-nique, samedi 5 décembre à 15h'])
  end

  it 'announces an online event from home, without any distance' do
    event = create(:outing, title: 'Papotage solidaire', online: true, metadata: { starts_at: saturday.change(min: 30) }, **paris)

    expect([content('outing', event).title, content('outing', event).body])
      .to eq(['Un rendez-vous en visio', 'Papotage solidaire, samedi 5 décembre à 15h30, depuis chez vous'])
  end

  it 'keeps the title of a request for help as its author wrote it, with its distance' do
    action = create(:solicitation, title: 'Besoin d’un coup de main pour MON déménagement !!', latitude: 48.8606, longitude: 2.3522)

    expect([content('action', action).title, content('action', action).body])
      .to eq(['Une entraide près de chez vous', "#{action.reload.title}, à 400 m"])
    expect(action.title).to eq('Besoin d’un coup de main pour MON déménagement !!')
  end

  it 'names a local group, without any number of members' do
    group = create(:neighborhood, name: 'Voisins du 11e')

    expect([content('neighborhood', group).title, content('neighborhood', group).body])
      .to eq(['Discuter avec vos voisins', 'Voisins du 11e'])
  end

  it 'names a national group, joined or not, without any distance' do
    group = create(:neighborhood, name: 'Les amoureux des livres', national: true)

    expect([content('neighborhood', group).title, content('neighborhood', group).body])
      .to eq(['Un groupe qui pourrait vous plaire', 'Les amoureux des livres'])
    expect([content('post_message', group).title, content('post_message', group).body])
      .to eq(['Discuter dans votre groupe', 'Les amoureux des livres'])
  end

  it 'invites to post in a joined local group' do
    group = create(:neighborhood, name: 'Voisins du 11e')

    expect([content('post_message', group).title, content('post_message', group).body])
      .to eq(['Dites bonjour à votre groupe', 'Voisins du 11e : un petit mot suffit pour faire connaissance.'])
  end

  it 'announces a reading path, a lieu solidaire, the Bonnes ondes and the volunteer gesture' do
    resource = create(:resource)
    poi = create(:poi, name: 'Bagagerie du 10e', latitude: 48.8566, longitude: 2.3792)

    expect([content('content_path', target_ids: [resource.id]).title, content('content_path', target_ids: [resource.id]).body])
      .to eq(['Pour mieux comprendre', '3 lectures courtes pour savoir comment agir'])
    expect([content('poi', poi).title, content('poi', poi).body])
      .to eq(['Un lieu solidaire près de chez vous', 'Bagagerie du 10e, à 2 km'])
    expect([content('smalltalk').title, content('smalltalk').body])
      .to eq(['Discuter en petit groupe', 'Les Bonnes ondes vous mettent en relation avec quelques personnes pour discuter.'])
    expect([content('become_ambassador').title, content('become_ambassador').body])
      .to eq(['Devenir bénévole', 'Le webinaire Bénévoles Entourage vous explique comment vous engager.'])
  end

  it 'leaves out the distance when the user has no place' do
    user.update_column(:address_id, nil)
    action = create(:contribution, title: 'Je prête ma perceuse', **paris)

    expect(described_class.new(user.reload, item('action', action)).body).to eq('Je prête ma perceuse')
  end

  it 'never titles a push « Votre prochain pas »' do
    group = create(:neighborhood, national: true)
    event = create(:outing, metadata: { starts_at: saturday })
    titles = %w[outing neighborhood post_message action content_path poi smalltalk become_ambassador].map do |kind|
      target = { 'outing' => event, 'neighborhood' => group, 'post_message' => group }[kind]
      content(kind, target).title
    end

    expect(titles).to all(satisfy { |title| !title.include?('prochain pas') })
  end

  it 'has nothing to say once the target is gone' do
    expect(content('outing', nil).available?).to be false
    expect(content('content_path', target_ids: [0]).available?).to be false
    expect(content('smalltalk').available?).to be true
  end
end
