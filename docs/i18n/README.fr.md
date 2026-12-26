# Video Locator

[English](../../README.md) · [简体中文](README.zh-CN.md) · [Français](README.fr.md) · [Русский](README.ru.md) · [Español](README.es.md) · [日本語](README.ja.md) · [한국어](README.ko.md)

<img src="../../website/assets/share-find-videos-fr.png" width="820" alt="Video Locator — Retrouvez une vidéo par tag ou scène et accédez au moment recherché." />

[Site officiel](https://ixiehao.github.io/VideoLocator/) · [Téléchargement et notes de version](https://github.com/ixiehao/VideoLocator/releases/latest)

**Dans quelle vidéo se trouve la scène dont vous vous souvenez ?** Video Locator organise votre vidéothèque personnelle sur votre Mac. Ajoutez vos propres tags aux moments importants ou activez la recherche visuelle pour reconnaître des scènes dans les vidéos indexées. Recherchez un tag ou décrivez la scène, puis ouvrez le résultat au bon moment dans la vidéo d’origine.

Pour repérer en un coup d’œil les moments forts d’un dossier, [ShotMap](https://ixiehao.github.io/ShotMap/fr/) rassemble les images choisies sur une planche par vidéo, avec des codes temporels en option.

## Installation

Sur la page de téléchargement, choisissez le DMG **Apple Silicon** ou **Intel** pour votre Mac. Les deux exigent macOS 14 ou une version ultérieure. Ouvrez le DMG et glissez Video Locator dans Applications. Les sommes SHA-256 figurent sur la page de version. Les deux versions sont signées ad hoc et ne sont pas notariées par Apple.


La bande de vignettes affiche toute la vidéo ou une fenêtre de 10 ou 30 secondes. Cliquez sur une vignette ou une étiquette pour accéder au moment choisi. Les vues normale et agrandie partagent la position.

## Se déplacer dans la vidéo

Placez le pointeur sur la vidéo et faites défiler avec la molette ou le trackpad pour avancer ou reculer. Maintenez **Option (⌥)** pour affiner le déplacement. Cela fonctionne dans l’aperçu et le lecteur agrandi. Au-dessus des vignettes, le défilement parcourt la bande de vignettes.

## Bibliothèque, tags et recherche

Ajoutez un dossier, prévisualisez une vidéo et appliquez un tag à l’image voulue. La recherche par nom ou par tag fonctionne sur les deux types de Mac. La recherche visuelle facultative exige Apple Silicon. Pour l’activer, installez Python 3.14, choisissez un modèle dans **Models & Runtimes**, puis indexez les images. SigLIP 2 permet des requêtes en anglais ou en chinois. Les tags et l’index restent dans le dossier de la bibliothèque.

[Guide de compilation](../BUILDING.md) · [Licence MIT](../../LICENSE)
