# Rapprochement sémantique des entraides

Une demande « Laver mon linge » doit trouver l'offre « Je propose de faire votre lessive », même si son
auteur l'a rangée dans une autre catégorie. On compare le **sens** des textes (titre et description)
plutôt que leur seule catégorie.

## Principe

- **Un modèle local** transforme chaque texte en vecteur (`EmbeddingServices::Model`) :
  `paraphrase-multilingual-mpnet-base-v2` quantifié en 8 bits (environ 295 Mo de fichiers), exécuté par ONNX
  Runtime via la gem `informers`. **Aucun texte n'est envoyé à un tiers.** Seuls les fichiers du modèle sont
  téléchargés : depuis **notre bucket S3** (`EMBEDDING_MODEL_BUCKET`, voir « Le modèle sur S3 »), ou à défaut
  depuis Hugging Face (développement).
- **Les vecteurs sont stockés dans Postgres avec pgvector** (table `embeddings`, colonne `vector` sans
  dimension fixe), pour pouvoir servir à d'autres rapprochements plus tard.
- **Le vecteur n'est jamais calculé pendant l'affichage de l'accueil, ni dans une requête.** À la création
  d'une entraide, ou quand son titre ou sa description change, sa demande de matching passe à l'état
  `pending` (`OpenaiRequest#run`). **Toutes les heures**, une tâche planifiée (`semantic_matching:process_pending`,
  `MatchingServices::PendingProcessor`) charge le modèle une fois, calcule les vecteurs et les recommandations
  de toutes les entraides en attente, puis s'arrête. Une entraide est donc recommandée au plus une heure
  après son écriture. Le moteur « Votre prochain pas » ne fait que lire les vecteurs.
- **Une règle unique** (`MatchingServices::Policy`) décide si un candidat est assez proche :
  - similarité ≥ 0,42 si le candidat est de la même catégorie ;
  - similarité ≥ 0,55 s'il est d'une autre catégorie ;
  - les candidats retenus sont classés par similarité, avec un bonus de 0,15 pour la même catégorie.

  Le sens prime : une offre mal rangée est trouvée dès qu'elle est nettement proche. Une offre de la
  même catégorie sans rapport n'est plus proposée.

## Ce qui change

| Où | Avant | Après (`SEMANTIC_MATCHING_ENABLED=true`) |
|---|---|---|
| Moteur, mode besoin | offres de la même section, la plus proche géographiquement | offres de moins de 30 jours proches par le sens, toutes sections ; rien tant que la demande n'a pas de vecteur (au plus une heure) |
| Recommandations d'une entraide (onglet « Matchings » du back-office) | assistant OpenAI, en panne depuis l'arrêt de l'API Assistants | calcul local, à l'heure : entraides de sens opposé, événements, groupes, lieux, ressources proches par le sens ; explication par gabarit |
| Supervision OpenAI | une demande sans résultat après 15 minutes est « bloquée » | un matching n'est « bloqué » qu'après 2 h 30 sans passage de la tâche |
| Entraide fermée | — | son vecteur est supprimé aussitôt |

Drapeau coupé (valeur par défaut) : le moteur garde l'ancien comportement par section, et aucun matching
n'est lancé (l'ancien appelait une API OpenAI qui n'existe plus).

## Répondre à un besoin par le sens (change `add-need-suggestions`)

Le moteur « Votre prochain pas » ne lisait le sens que pour les offres. Il le lit désormais pour les **lieux
solidaires, les événements, les groupes et les contenus**, et propose à l'auteur d'une offre les **demandes** proches
de son offre. Décisions du PM du 10/12/2026.

- **Drapeaux** (API) :
  - `SEMANTIC_NEED_TYPES` : liste, parmi `poi,outing,neighborhood,content,request`, des types qui répondent par le sens.
    **Vide par défaut** : le moteur se comporte exactement comme avant (offres par le sens, lieux par la table fixe,
    événements et groupes par section). La mise en service se fait d'un coup, après l'étalonnage (tous les types).
  - `SEMANTIC_NEED_REPLACE_HERO=true` : une nouvelle demande remplace la suggestion principale en cours.
  - `SEMANTIC_MATCHING_ENABLED=false` coupe tout.
- **Ordre** (`NextSteps::Selector`), pour un besoin « Service, Vêtement, Équipement, Produit d'hygiène » :
  offre, lieu, événement, contenu, groupe ; pour « Temps de partage » : événement, offre, groupe, Bonnes ondes,
  contenu. Bonnes ondes est proposé sans lire le texte.
- **Seuils par type** (`MatchingServices::Policy`) : `SEMANTIC_MATCHING_<TYPE>_SAME_CATEGORY_MIN` et
  `SEMANTIC_MATCHING_<TYPE>_OTHER_CATEGORY_MIN`, avec `TYPE` parmi `OFFER`, `REQUEST`, `POI`, `OUTING`, `NEIGHBORHOOD`,
  `RESOURCE`. Sans valeur propre, un type garde 0,42 et 0,55. La « même catégorie » est la catégorie de la
  table `SECTION_POI_CATEGORIES` pour un lieu (bonus, plus un filtre), les centres d'intérêt communs pour un événement ou
  un groupe, le contenu épinglé pour le profil.
- **Lieux** : sens seulement, sans repli sur la table, dans `min(rayon de déplacement, 5 km)`. **Événements** : en
  ligne ou de la zone, à moins de 30 jours. **Contenus** : un mini-parcours de 1 à 3 contenus non lus
  (à confirmer avec les équipes mobile avant d'activer `content`).
- **Le catalogue est vectorisé par la tâche horaire** (`EmbeddingServices::Catalog`, après les entraides en attente,
  `CATALOG_MAX_MINUTES` = 15 par défaut) : événements à venir (30 jours), groupes publics, lieux validés, contenus
  actifs. `process_pending` ne charge le modèle que s'il y a quelque chose à vectoriser. Premier remplissage :
  `semantic_matching:backfill_catalog` (`MAX_MINUTES`, 60 par défaut), dans un dyno ponctuel de 2,5 Go, **avant**
  d'activer `SEMANTIC_NEED_TYPES`. Coût mesuré : environ 12 ms par texte de 120 caractères, 42 ms à 400, 361 ms à
  2 000 (1 thread, hors Rails) ; un catalogue de 10 000 lieux demande de l'ordre de 7 minutes, une fois. Tant que
  `SEMANTIC_MATCHING_ENABLED` n'est pas à `true`, la tâche horaire ne vectorise pas le catalogue.
- **Remplacement de la suggestion principale** : une seule fois par demande, seulement si la demande a un vecteur et une
  réponse par le sens, et si la suggestion en cours n'a pas été ouverte. L'ancienne passe au statut `superseded` et
  n'est **pas** comptée comme proposée : elle peut revenir au cycle de 7 jours suivant. Le coût : un appel de
  l'accueil recalcule les candidats de besoin (jusqu'à quatre requêtes de similarité) tant qu'une demande récente n'a
  pas encore donné lieu à un remplacement.
- **Auteur d'une offre** : sa dernière offre ouverte de moins de 30 jours, si elle est plus récente que sa dernière
  demande, devient son besoin : il se voit proposer des demandes proches (type `request`).
- **Délai d'expiration des requêtes en production : 2 s.** Chaque fournisseur filtre par zone et exclusions avant la
  similarité, avec `LIMIT 50`. Avant d'activer un type : `EXPLAIN (ANALYZE)` de sa requête sur la préprod, et relever le
  nombre de requêtes de l'accueil.

## Alerter d'un nouveau contenu (change `add-new-content-alerts`)

Quand une offre, une demande ou un événement apparaît, les personnes dont une demande ou une offre de moins de
30 jours lui est proche par le sens sont prévenues par un push. Trois relations : demande → offre, demande →
événement, offre → demande. Une paire est « fraîche » si l'un des deux côtés a été créé depuis moins de 24 h ;
elle est proposée une fois (index unique de la table `content_alerts`, qui ne contient aucun texte).

| Réglage | Défaut | Rôle |
|---|---|---|
| `SEMANTIC_ALERTS_MODE` | `off` | `off` : rien. `dry_run` : compte les paires qu'on proposerait (totaux dans le journal de l'application), n'écrit rien. `moderated` : propose, un modérateur valide avant l'envoi. `auto` : propose et valide d'un coup |
| `SEMANTIC_ALERT_MARGIN` | `0.05` | ajoutée au seuil du type (plus exigeant que la carte d'accueil) |
| `SEMANTIC_ALERT_DAILY_CAP` / `_WEEKLY_CAP` / `_PER_ACTION_CAP` | 1 / 2 / 3 | plafonds par jour et par semaine (heure de Paris) et par demande |
| `SEMANTIC_ALERT_HOURS` | `9-20` | envoi de 9 h à 19 h 59, heure de Paris |

Les alertes ne tournent que si `SEMANTIC_MATCHING_ENABLED` est actif. Elles sont proposées puis envoyées à chaque
passage de `process_pending`, **en SQL, sans charger le modèle** : elles tournent même quand rien n'attend. Une
panne de ce pas n'échoue jamais le passage (elle est notée dans la ligne de résultat, `alerts[failed=…]`).

- **Qui** : la cible de l'envoi hebdomadaire des suggestions (compte validé, connecté depuis moins de 180 jours,
  ni bloqué ni équipe). Jamais son propre contenu, un membre bloqué, un événement réservé aux femmes pour un
  homme, une demande déjà rejointe ou répondue, ni un contenu au-delà de sa distance de déplacement (un événement
  en ligne n'a pas de lieu).
- **Une alerte par personne et par passage** : la plus proche ; les autres paires du passage sont notées `skipped`
  (`capped`) et non reportées. Pas de nouvelle proposition tant qu'une alerte de la personne attend.
- **Validation** : page « Alertes de nouveau contenu » du back-office (menu Modérer). Valider = elle part au
  prochain passage, entre 9 h et 20 h. Sans décision en 48 h, ou validée mais jamais partie, elle expire.
- **Envoi** : les contrôles sont refaits à l'envoi (éligibilité, demande ouverte, contenu visible, plafonds) ;
  pas deux push le même jour, le push hebdomadaire des suggestions comptant. Le titre du push est le titre du
  contenu, le corps une phrase courte ; jamais le texte de la demande ni l'auteur du contenu. Une notification
  dans l'application accompagne le push.
- **Conservation** : le journal est supprimé 30 jours après la fermeture de la demande, au plus tard 90 jours après
  l'envoi (ou la proposition si rien n'est parti), par `semantic_matching:purge`.

Passer en production : `dry_run` d'abord pour dimensionner (totaux seulement), puis `moderated` plusieurs semaines
(`semantic_matching:alerts_report` donne le taux de validation), `auto` ensuite, sur décision produit.

## Les tâches

| Tâche | Rôle | Où / quand |
|---|---|---|
| `semantic_matching:process_pending` | calcule vecteurs et recommandations des entraides en attente, puis vectorise le catalogue ; sans rien à faire, s'arrête avant de charger le modèle | Heroku Scheduler, **toutes les heures**, dyno ponctuel d'au moins 2,5 Go (Performance-M) sur l'application back-office |
| `semantic_matching:backfill_catalog` | vectorise les événements, groupes, lieux et contenus (avant d'activer `SEMANTIC_NEED_TYPES`) | une fois, dyno ponctuel d'au moins 2,5 Go |
| `semantic_matching:purge` | supprime les vecteurs inutilisables (RGPD) | Heroku Scheduler, chaque jour, dyno standard |
| `semantic_matching:backfill` | vectorise les entraides ouvertes de moins de 30 jours (avant d'activer) | une fois, dyno ponctuel d'au moins 2,5 Go |
| `semantic_matching:publish_model` | envoie les fichiers du modèle sur S3 | une fois par modèle, depuis un poste de développement |
| `semantic_matching:download_model` | récupère le modèle et vectorise un texte : vérifie qu'un dyno sait le faire | à la demande |
| `semantic_matching:alerts_report` | totaux des alertes de nouveau contenu par semaine, type et statut, et taux de validation (sans identifiant) | à la demande, `WEEKS=8` |
| `semantic_matching:calibrate` | rejoue le jeu étiqueté avec le modèle et les seuils en place | à la demande |

`process_pending` accepte `LIMIT` (500 entraides au plus par passage), `MAX_MINUTES` (45 : il ne démarre plus
d'entraide ensuite, le reste attend l'heure suivante) et `RETRY_ERRORS=true` (remet en attente les matchings en
erreur, qui ne sont sinon relancés qu'à la prochaine modification de l'entraide). Un verrou Postgres
empêche deux passages simultanés. Si le modèle est introuvable (bucket injoignable), le passage échoue avant de
toucher une entraide, et elles restent en attente.

## Le modèle sur S3

Le dyno ponctuel démarre avec un disque vide : à chaque passage qui a du travail, les 4 fichiers du modèle
(config, tokenizer, `onnx/model_quantized.onnx`) sont copiés depuis notre bucket, dans la même région
(`ModelFiles`). Les fichiers sont publics par nature (pas de donnée personnelle) mais le bucket reste privé.

Variables (application back-office, et poste de développement pour la publication) :

- `EMBEDDING_MODEL_BUCKET` : nom du bucket (région `eu-west-1`, identifiants `ENTOURAGE_AWS_*` de `Storage::Bucket`) ;
- `EMBEDDING_MODEL_PREFIX` : préfixe des clés, `embedding-models` par défaut ;
  la clé est `<préfixe>/<nom du modèle>/<fichier>`, soit la disposition de Hugging Face.

Publier : `EMBEDDING_MODEL_BUCKET=… bin/rails semantic_matching:publish_model` (télécharge depuis Hugging Face si
le cache local est vide, puis envoie). Changer de modèle (`EMBEDDING_MODEL`) = le publier sous son nom, puis
changer la variable : les vecteurs de l'ancien modèle sont purgés.

Sans `EMBEDDING_MODEL_BUCKET` (développement, tests), `informers` télécharge depuis Hugging Face au premier
usage ; les tests n'utilisent jamais le vrai modèle.

## Mise en route

Les commandes `heroku` sont à lancer par une personne habilitée.

1. Déployer (la migration active l'extension `vector`). Les applications ne lisent pas la base de l'add-on
   Heroku Postgres mais celle de leur `DATABASE_URL`, une instance RDS PostgreSQL : c'est elle qu'il faut
   vérifier, avant de déployer, avec les identifiants de l'application (`DATABASE_URL`, jamais affichée) :
   `psql "$(heroku config:get DATABASE_URL -a <app>)" -c "SELECT name, default_version, installed_version FROM pg_available_extensions WHERE name = 'vector'"`.
   Une ligne = l'extension est proposée ; aucune = la version de PostgreSQL de l'instance ne la propose pas.
   Après le déploiement, `installed_version` est renseigné, et `schema_migrations` contient `20261201100000`. Il n'y a plus de process à démarrer : `worker_embeddings` n'existe plus.
2. Créer le bucket (ou un préfixe d'un bucket existant) et y publier le modèle (`publish_model`).
3. Poser `EMBEDDING_MODEL_BUCKET` sur le back-office et vérifier que le modèle se charge dans un dyno
   ponctuel de 2,5 Go : de préférence par un job temporaire de Heroku Scheduler (`bin/rails
   semantic_matching:download_model`, Performance-M, « Run once »), qu'on supprime ensuite. Un
   `heroku run:detached --size=performance-m …` lancé **par une personne habilitée** convient aussi ; il n'est jamais
   lancé par l'assistant de développement (voir `CLAUDE.md`).
4. `semantic_matching:backfill` dans un dyno ponctuel d'au moins 2,5 Go : vectorise les entraides ouvertes de
   moins de 30 jours.
5. **Planifier** dans Heroku Scheduler (back-office) : `bin/rails semantic_matching:process_pending` toutes les
   heures (dyno Performance-M), et `bin/rails semantic_matching:purge` chaque jour. La tâche horaire doit tourner
   **avant** d'activer le drapeau : sans elle, une entraide publiée après l'activation reste sans vecteur, donc
   sans réponse, tant que personne ne la traite.
6. `SEMANTIC_MATCHING_ENABLED=true` sur l'API et sur le back-office.

Retour arrière : `SEMANTIC_MATCHING_ENABLED=false`. Le moteur retrouve son comportement par section, et plus
aucun matching n'est mis en attente.

## Mémoire et taille du modèle

Mesuré (mpnet q8) : Rails ~180 Mo + tokenizer ~280 Mo + réseau ONNX ~350 Mo = **~810 Mo en régime, ~935 Mo au pic**
du chargement. Le calcul d'un lot ajoute 15 Mo. Le tokenizer (250 000 mots, 17 Mo de fichier) et la table
d'embeddings du vocabulaire (192 des 278 Mo du réseau) en sont l'essentiel : c'est le prix du multilinguisme.
Les réglages d'ONNX Runtime (niveau d'optimisation, allocateur, prepacking) n'y changent rien.

Pourquoi un dyno ponctuel plutôt qu'un worker de 512 Mo : le worker ne tient pas. Avec un lancement horaire sur un
dyno ponctuel dimensionné à la demande, la mémoire n'est plus une contrainte et on ne paie que les minutes du
passage.

**Un modèle uniquement français ?** Essayé avec `dangvantuan/sentence-camembert-base` (exporté en ONNX q8 : 111 Mo, Rails +
modèle à 385 Mo au pic, donc dans 512 Mo). Il ne convient pas : entraîné sur des phrases entières, il tasse les
similarités et classe mal un besoin court face à une offre. Sur le jeu d'étalonnage, aucun seuil n'atteint mpnet
(au mieux 13 bonnes offres et 5 mauvaises, contre 16 et 0 ; à seuils plus stricts, les bonnes offres disparaissent
avant les mauvaises).

**Élaguer mpnet (français et anglais) ?** Retirer du vocabulaire les mots qui ne servent pas garderait les poids, donc
la qualité, et ramènerait les fichiers de 295 Mo à environ 130 Mo (estimation, non réalisée), soit autant de moins
à copier depuis S3 à chaque passage, et environ 400 Mo avec Rails. À ce stade le gain est faible : le passage
horaire n'a de téléchargement que lorsqu'il y a du travail, et la mémoire n'est pas bloquante. À reconsidérer si
le volume de transfert S3 ou le temps de démarrage devient un sujet ; il faudrait alors réexporter le modèle (outil
hors ligne), le republier sur S3 et refaire l'étalonnage.

## Étalonner

`bin/rails semantic_matching:calibrate` rejoue un jeu de demandes et d'offres étiquetées
(`spec/fixtures/semantic_matching/calibration.yml`, fictif, ou `CALIBRATION=chemin`) avec le modèle et
les seuils en place. Il indique, pour chaque demande, l'offre suggérée quand une bonne offre existe, et
l'offre inadaptée suggérée quand aucune n'existe.

Résultats sur le jeu fictif (18 demandes, 27 offres) :

| Modèle | Bonne offre en tête | Mauvaise | Rien | Sans bonne offre : suggestion inadaptée | Mémoire |
|---|---|---|---|---|---|
| mpnet (768) | 16 | 0 | 2 | 3 | 940 Mo |
| MiniLM (384) | 14 | 2 | 2 | 3 | 690 Mo |
| multilingual-e5-small, e5-base | écartés : similarités tassées entre 0,80 et 0,92, aucun seuil possible | | | | |

Les seuils se règlent sans livraison : `SEMANTIC_MATCHING_SAME_CATEGORY_MIN`,
`SEMANTIC_MATCHING_OTHER_CATEGORY_MIN`, `SEMANTIC_MATCHING_SAME_CATEGORY_BONUS`. **À refaire sur de
vraies entraides étiquetées** : le jeu fictif est petit et a été écrit par nous.

Le jeu contient aussi des lieux, événements, groupes et contenus fictifs, avec des étiquettes sur une dizaine de
demandes (`relevant_pois`, `related_pois`…). `semantic_matching:calibrate` imprime un rapport par type, avec les seuils
du type. Résultats avec mpnet et les seuils par défaut : lieux 4 bonnes sur 6 (2 rien, 0 mauvaise, 0 suggestion
inadaptée sans bonne réponse) ; événements 1 sur 1 attendue, groupes 2 sur 2, contenus 3 sur 3 (aucune mauvaise ;
les demandes étiquetées sans réponse attendue ne reçoivent rien). Échantillon très petit : il ne dit pas que les
seuils par défaut conviennent, seulement qu'ils ne sont pas absurdes.

**Étalonnage a priori** (décision du 10/12/2026) : l'équipe étiquette un jeu de paires réelles (demande, candidat de
chaque type : répond, voisine, sans rapport) **avant** la mise en production ; on l'évalue juste avant, avec
`CALIBRATION=chemin bin/rails semantic_matching:calibrate`, et on règle les seuils par type. Le fichier reste hors du
dépôt et est supprimé après usage ; le DPO est prévenu (de vrais textes servent à régler l'outil).

Remarque : le modèle calcule par lots ; la composition d'un lot déplace une similarité de quelques millièmes, de quoi
faire basculer un cas limite. `Calibration` vectorise donc les offres, puis les demandes, puis les autres types, pour
que le rapport des offres reste stable quand on ajoute des types.

## RGPD

- Le texte des entraides ne quitte pas nos serveurs.
- Un vecteur est une donnée personnelle dérivée : il est supprimé à la fermeture de l'entraide (la
  suppression d'un compte ferme ses entraides) et purgé chaque jour au-delà de 30 jours, ou quand
  l'événement est passé.
- Les vecteurs des lieux, contenus, événements et groupes décrivent du contenu public : ils ne sont pas personnels.
  Le vecteur d'une demande ou d'une offre l'est, avec le même régime. Un lieu qui n'est plus validé et un groupe
  devenu privé perdent leur vecteur à la purge.
- Le modèle ne déduit rien d'autre que la proximité de deux textes : pas de classement des personnes.
