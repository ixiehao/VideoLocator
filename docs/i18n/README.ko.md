# Video Locator

[English](../../README.md) · [简体中文](README.zh-CN.md) · [Français](README.fr.md) · [Русский](README.ru.md) · [Español](README.es.md) · [日本語](README.ja.md) · [한국어](README.ko.md)

<img src="../../website/assets/share-find-videos-ko.png" width="820" alt="Video Locator — 태그나 장면으로 영상을 찾고 해당 시점으로 이동하세요." />

[웹사이트](https://ixiehao.github.io/VideoLocator/) · [다운로드 및 릴리스 노트](https://github.com/ixiehao/VideoLocator/releases/latest)

**기억나는 그 장면은 어느 영상에 있을까요?** Video Locator는 Mac에서 개인 영상 라이브러리를 정리하는 도구입니다. 중요한 장면에 직접 태그를 달거나 장면 검색을 켜서 인덱싱된 영상의 내용을 자동으로 인식할 수 있습니다. 태그나 장면 설명으로 검색한 뒤, 결과를 클릭해 원본 영상의 해당 시점으로 이동하세요.

폴더 속 영상의 주요 장면을 한눈에 보려면 [ShotMap](https://ixiehao.github.io/ShotMap/ko/)으로 선택한 프레임을 영상마다 한 장의 스토리보드로 정리하세요. 타임코드도 표시할 수 있습니다.

## 설치

릴리스 페이지에서 Mac에 맞는 **Apple Silicon** 또는 **Intel** DMG를 선택하세요. 두 버전 모두 macOS 14 이상이 필요합니다. DMG를 열고 Video Locator를 응용 프로그램 폴더에 넣으세요. 릴리스 페이지에서 SHA-256 체크섬을 확인할 수 있습니다. 앱은 애드혹 서명되었으며 Apple 공증은 받지 않았습니다.


필름스트립에서 전체 영상, 10초 또는 30초 범위를 보고 썸네일과 태그를 눌러 해당 위치로 이동할 수 있습니다. 일반 미리보기와 확대 보기의 재생 위치가 동기화됩니다.

## 스크롤로 탐색하고 미세 조정하기

동영상 위에 포인터를 두고 마우스 휠이나 트랙패드로 스크롤하면 앞뒤로 이동합니다. **Option (⌥)** 키를 누르면 이동 폭을 줄일 수 있습니다. 일반 미리보기와 확대 플레이어에서 모두 사용할 수 있습니다. 썸네일 위에서 스크롤하면 썸네일 목록이 움직입니다.

## 라이브러리, 태그 및 검색

폴더를 추가하고 동영상을 미리 본 뒤 원하는 프레임에 태그를 추가하세요. 두 빌드 모두 파일명과 태그로 검색할 수 있습니다. 선택 기능인 장면 검색에는 Apple Silicon이 필요합니다. Python 3.14를 설치하고 **Models & Runtimes**에서 모델을 선택한 다음 프레임 인덱스를 만드세요. SigLIP 2는 영어와 중국어 검색을 지원합니다. 태그와 인덱스는 라이브러리 폴더에 저장됩니다.

[빌드 안내](../BUILDING.md) · [라이선스 MIT](../../LICENSE)
