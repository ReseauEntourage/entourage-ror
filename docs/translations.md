# Traductions automatiques (Google Cloud Translation)

Les textes des actions, événements, groupes de voisins et messages de groupe sont traduits dans les 8 langues de `Translation::LANGUAGES`
par l'API officielle **Cloud Translation, édition Basic (v2)**, appelée par `TranslationServices::GoogleClient`. Elle remplace le scraping de
`translate.google.com`, bloqué par un captcha.

## Ce qui est traduit

- `chat_message.content` des groupes (action, événement, groupe de voisins, Smalltalk) ;
- `entourage.title` / `description` (hors conversations) ; `neighborhood.name` / `description`.
- **Jamais** les messages des conversations privées entre utilisateurs (`Translatable#translatable?` : ni mis en file par
  `TranslationObserver`, ni envoyés par `translate!`). Les traductions déjà stockées pour ces messages ne sont pas supprimées par le code.

## Configuration

| Variable | Rôle |
|---|---|
| `GOOGLE_TRANSLATE_API_KEY` | clé de l'API, **restreinte à Cloud Translation** dans la console Google Cloud. Sans clé : rien n'est traduit (aucune erreur). |
| `DISABLE_TRANSLATIONS_ON_WRITE` / `_ON_READ` | interrupteurs existants |

À régler dans la console Google Cloud, pas dans le code : **un quota quotidien de caractères** et **une alerte de budget**. Ce sont les garde-fous
contre une boucle qui dépenserait.

La clé voyage dans l'en-tête `X-Goog-Api-Key`, jamais dans l'URL ; les messages d'erreur ne contiennent jamais le texte envoyé.

## Comportement en cas d'erreur

Toute erreur de l'API lève `TranslationServices::GoogleClient::RequestFailed` : `TranslatorJob` est relancé par Sidekiq et **rien n'est stocké**
(avant, une traduction vide `""` était enregistrée sans bruit). Un texte déjà traduit depuis le même texte source n'est pas renvoyé à l'API
(modification d'un seul champ, reprise après échec) : l'API se paie au caractère.

La page de supervision « Traductions » teste le service à la demande (7 caractères facturés).

## Estimer le coût

`rake translations:cost_estimate MONTHS=3` : **lecture seule** (transaction `READ ONLY`, délai de 120 s), **agrégats seulement** (aucun identifiant,
aucun contenu). Il compte les caractères réellement envoyés (texte seul, balises HTML retirées) × le nombre de langues cibles (7, ou 8 si la langue
de l'auteur n'est pas supportée), par mois, par source et par type de message, puis chiffre quatre scénarios au tarif Basic (20 USD par million de
caractères, 500 000 gratuits par mois).
