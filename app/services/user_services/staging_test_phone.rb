module UserServices
  # Numéros de test pour les tests automatisés de l'app mobile en préprod.
  #
  # En préprod uniquement, un numéro de la plage fictive ARCEP 06 39 98 xx xx
  # (jamais attribuée à un abonné) reçoit toujours le même code SMS, ce qui
  # permet d'automatiser la création de compte et la première connexion sans
  # lire le code dans Slack. Partout ailleurs (production, dev, test), le code
  # reste aléatoire.
  class StagingTestPhone
    CODE = '000000'.freeze
    PATTERN = /\A\+3363998\d{4}\z/

    def self.test_number?(phone)
      return false unless EnvironmentHelper.staging?

      Phone::PhoneBuilder.new(phone: phone).format.to_s.match?(PATTERN)
    end

    # Code fixe pour un numéro de test en préprod, nil sinon.
    def self.fixed_code_for(phone)
      CODE if test_number?(phone)
    end
  end
end
