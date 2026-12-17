# Traductions automatiques (Google Cloud Translation)

Les textes des actions, événements, groupes de voisins et messages de groupe sont traduits dans les langues de `Translation::LANGUAGES`
(l'allemand et l'ukrainien en ont été retirés temporairement : les y remettre pour les traduire de nouveau)
par l'API officielle **Cloud Translation, édition Basic (v2)**, appelée par `TranslationServices::GoogleClient`. Elle remplace le scraping de
`translate.google.com`, bloqué par un captcha.

## Ce qui est traduit

- `chat_message.content` des groupes (action, événement, groupe de voisins, Smalltalk) ;
- `entourage.title` / `description` (hors conversations) ; `neighborhood.name` / `description`.
- Les messages des **conversations privées** entre utilisateurs ne sont traduits **que si les participants lisent des langues différentes**, et
  seulement vers la langue des autres participants acceptés qui diffère de celle de l'auteur (`Translatable#languages_to_translate`). Une
  conversation entre deux francophones n'est ni mise en file par `TranslationObserver`, ni envoyée à l'API. Une langue que l'app ne traduit pas
  (ex. `pt`) est lue dans l'original. Si un participant change de langue, seuls les nouveaux messages suivent.
- Les **diffusions** (`broadcast`, le même texte envoyé à des milliers de conversations) sont mémorisées dans Redis 30 jours
  (`TranslationServices::Memo`, clé = empreinte du texte) : un texte n'est facturé qu'une fois par langue.

## Configuration

| Variable | Rôle |
|---|---|
| `GOOGLE_TRANSLATE_API_KEY` | clé de l'API, **restreinte à Cloud Translation** dans la console Google Cloud. Sans clé : rien n'est traduit (aucune erreur). |
| `DISABLE_TRANSLATIONS_ON_WRITE` / `_ON_READ` | interrupteurs existants |

À régler dans la console Google Cloud, pas dans le code : **un quota quotidien de caractères** et **une alerte de budget**. Ce sont les garde-fous
contre une boucle qui dépenserait.

La clé voyage dans l'en-tête `X-Goog-Api-Key`, jamais dans l'URL ; les messages d'erreur ne contiennent jamais le texte envoyé.

## Notifications : la traduction ne doit jamais les bloquer

`PushNotificationTriggerObserver` ne déclenche **pas** la notification d'un nouveau `ChatMessage` à sa création : elle part à la **création
de sa ligne `Translation`**. Conséquence, et règle de ce code : `Translatable#translate!` **enregistre toujours la ligne**, qu'il traduise ou non
(pas de clé, `DISABLE_TRANSLATIONS_ON_WRITE`, conversation privée de même langue, service en panne, quota dépassé, clé refusée). La
notification part donc dans tous les cas, avec le texte original quand il n'y a pas de traduction (`PushNotificationTrigger::I18nStruct`).
`TranslationObserver` confie toujours un message au job, même quand les traductions sont désactivées.
`spec/services/translation_push_notifications_spec.rb` vérifie ces cas : une seule notification par message, jamais deux.

## Comportement en cas d'erreur

Une erreur de l'API (`TranslationServices::GoogleClient::RequestFailed`) n'est jamais avalée : `translate!` enregistre ce qui a pu être traduit
(jamais de traduction vide), **puis lève l'erreur** pour que `TranslatorJob` soit relancé (8 essais en une heure environ). La reprise ne
renotifie pas : la ligne existe, elle est seulement mise à jour. Les erreurs qui ne passeront pas (clé refusée, requête invalide : 4xx hors
408/429) ne sont pas relancées mais remontées à Sentry. Un texte déjà traduit depuis le même texte source n'est pas renvoyé à l'API (modification
d'un seul champ, reprise après échec) : l'API se paie au caractère.

La page de supervision « Traductions » teste le service à la demande (7 caractères facturés).

## Estimer le coût

`rake translations:cost_estimate MONTHS=3` : **lecture seule** (transaction `READ ONLY`, délai de 120 s), **agrégats seulement** (aucun identifiant,
aucun contenu). Il compte les caractères réellement envoyés (texte seul, balises HTML retirées) × le nombre de langues cibles (5, ou 6 si la langue
de l'auteur n'est pas supportée), par mois, par source et par type de message, puis chiffre quatre scénarios au tarif Basic (20 USD par million de
caractères, 500 000 gratuits par mois). Les conversations privées sont chiffrées comme le code les traduit : vers la langue des autres participants
quand elle diffère, diffusions comptées une fois par langue.

La supervision ne juge pas les conversations privées (ni « manquantes », ni « partielles ») : elles n'ont le plus souvent aucune traduction, ou
une seule langue.

## Rattraper l'historique

Pendant les mois où le scraping de `translate.google.com` échouait, les textes ont été enregistrés sans traduction. Trois commandes les
rattrapent, selon les règles actuelles (`TranslationServices::Backlog` : une traduction manque quand la ligne n'existe pas ou que le champ est vide
dans une langue cible) :

| Commande | Rôle |
|---|---|
| `rake translations:backfill_estimate MONTHS=4` | **évaluation**, lecture seule, agrégats : par mois, les textes, ceux qui manquent une traduction, les caractères à envoyer, puis le coût du rattrapage des N derniers mois |
| `rake translations:backfill FROM=2026-12-01` | **à blanc** : par mois et par source, ce qui serait envoyé, et jusqu'où va le plafond. N'envoie et n'écrit rien |
| `rake translations:backfill FROM=2026-12-01 DRY_RUN=false MAX_CHARS=1200000` | **rattrapage** : traduit les plus récents d'abord, sur `THREADS=4` fils, jusqu'à `MAX_CHARS` caractères envoyés (1 000 000 par défaut, ~20 USD) |

- **Aucune notification.** Créer la ligne `Translation` d'un ancien message ou d'une ancienne action déclencherait sa notification (voir plus
  haut). Le rattrapage coupe `PushNotificationTriggerObserver` pour `Translation`, dans son propre process et le temps qu'il tourne, et ne le
  rétablit qu'une fois toutes les traductions en cours terminées. Les textes de moins d'un jour sont laissés à `TranslatorJob` (`TO` ne peut pas
  être plus récent). Il ne passe jamais par Sidekiq : les workers notifieraient.
- **Relançable** : ce qui est traduit n'est pas renvoyé. Il s'arrête de lui-même au plafond, sur une erreur de l'API qui dure (quota du jour,
  clé refusée) après quelques essais, et sur Ctrl-C ou SIGTERM ; ce qui a été traduit est gardé.
- **Quota.** Le rattrapage consomme le quota quotidien de la console Google Cloud : laisser de la place au trafic du jour (de l'ordre de
  200 000 caractères), sinon les traductions courantes échouent jusqu'au lendemain (les notifications partent quand même, avec le texte original).
- Les caractères comptés sont ceux réellement facturés : `TranslationServices::GoogleClient` publie chaque requête
  (`translate.cloud_translation`, nombre de caractères et langue cible, jamais le texte), et seules les requêtes réussies sont comptées.
