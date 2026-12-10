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

## Les tâches

| Tâche | Rôle | Où / quand |
|---|---|---|
| `semantic_matching:process_pending` | calcule vecteurs et recommandations des entraides en attente ; sans rien en attente, s'arrête avant de charger le modèle | Heroku Scheduler, **toutes les heures**, dyno ponctuel d'au moins 2,5 Go (Performance-M) sur l'application back-office |
| `semantic_matching:purge` | supprime les vecteurs inutilisables (RGPD) | Heroku Scheduler, chaque jour, dyno standard |
| `semantic_matching:backfill` | vectorise les entraides ouvertes de moins de 30 jours (avant d'activer) | une fois, dyno ponctuel d'au moins 2,5 Go |
| `semantic_matching:publish_model` | envoie les fichiers du modèle sur S3 | une fois par modèle, depuis un poste de développement |
| `semantic_matching:download_model` | récupère le modèle et vectorise un texte : vérifie qu'un dyno sait le faire | à la demande |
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
3. Poser `EMBEDDING_MODEL_BUCKET` sur le back-office et vérifier :
   `heroku run:detached --size=performance-m bin/rails semantic_matching:download_model -a <back-office>`.
4. `semantic_matching:backfill` dans un dyno ponctuel d'au moins 2,5 Go : vectorise les entraides ouvertes de
   moins de 30 jours.
5. `SEMANTIC_MATCHING_ENABLED=true` sur l'API et sur le back-office.
6. Planifier dans Heroku Scheduler (back-office) : `bin/rails semantic_matching:process_pending` toutes les
   heures (dyno Performance-M), et `bin/rails semantic_matching:purge` chaque jour.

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
vraies entraides étiquetées par l'équipe terrain** : le jeu fictif est petit et a été écrit par nous.

## RGPD

- Le texte des entraides ne quitte pas nos serveurs.
- Un vecteur est une donnée personnelle dérivée : il est supprimé à la fermeture de l'entraide (la
  suppression d'un compte ferme ses entraides) et purgé chaque jour au-delà de 30 jours, ou quand
  l'événement est passé.
- Le modèle ne déduit rien d'autre que la proximité de deux textes : pas de classement des personnes.
