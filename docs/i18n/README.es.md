# Video Locator

[English](../../README.md) · [简体中文](README.zh-CN.md) · [Français](README.fr.md) · [Русский](README.ru.md) · [Español](README.es.md) · [日本語](README.ja.md) · [한국어](README.ko.md)

<img src="../../website/assets/share-find-videos-es.png" width="820" alt="Video Locator — Encuentra vídeos por etiqueta o escena y salta al momento buscado." />

[Sitio web](https://ixiehao.github.io/VideoLocator/) · [Descarga y notas de la versión](https://github.com/ixiehao/VideoLocator/releases/latest)

**¿En qué vídeo estaba esa escena que recuerdas?** Video Locator te ayuda a organizar tu videoteca personal en el Mac. Añade tus propias etiquetas a los momentos importantes o activa la búsqueda visual para reconocer escenas en los vídeos indexados. Busca una etiqueta o describe la escena y haz clic en un resultado para ir a ese punto del vídeo original.

Para ver de un vistazo los momentos destacados de toda una carpeta, [ShotMap](https://ixiehao.github.io/ShotMap/es/) reúne los fotogramas elegidos en un mosaico por vídeo, con códigos de tiempo opcionales.

## Instalación

Elige el DMG para **Apple Silicon** o **Intel** en la página de la versión. Ambos requieren macOS 14 o posterior. Abre el DMG y arrastra Video Locator a Aplicaciones. La página de la versión incluye las sumas SHA-256. La aplicación está firmada ad hoc y carece de notarización de Apple.


La tira de fotogramas muestra el vídeo completo o intervalos de 10 o 30 segundos. Pulsa una miniatura o etiqueta para ir a ese momento. Las vistas normal y ampliada comparten la posición.

## Desplazamiento y ajuste fino

Coloca el puntero sobre el vídeo y usa la rueda del ratón o el trackpad para avanzar o retroceder. Mantén pulsada **Opción (⌥)** para dar pasos más pequeños. Funciona en la vista previa y en el reproductor ampliado. Sobre las miniaturas, el desplazamiento sigue recorriendo la tira de miniaturas.

## Biblioteca, etiquetas y búsqueda

Añade una carpeta, abre un vídeo y etiqueta el fotograma que quieras guardar. La búsqueda por nombre y etiqueta funciona en ambas versiones. La búsqueda visual opcional requiere Apple Silicon. Instala Python 3.14, elige un modelo en **Models & Runtimes** y crea el índice de fotogramas. SigLIP 2 admite consultas en inglés y chino. Las etiquetas y el índice quedan en la carpeta de la biblioteca.

[Guía de compilación](../BUILDING.md) · [Licencia MIT](../../LICENSE)
