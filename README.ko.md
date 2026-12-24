# Video Locator

[English](README.md) · [简体中文](README.zh-CN.md) · [Français](README.fr.md) · [Русский](README.ru.md) · [Español](README.es.md) · [日本語](README.ja.md) · [한국어](README.ko.md)

[웹사이트](https://ixiehao.github.io/VideoLocator/) · [다운로드 및 릴리스 노트](https://github.com/ixiehao/VideoLocator/releases/latest)

로컬 동영상에서 원하는 장면을 찾으세요. 프레임에 태그를 달고 검색 결과에서 해당 시점으로 바로 이동할 수 있습니다.

## 설치

릴리스 페이지에서 Mac에 맞는 **Apple Silicon** 또는 **Intel** DMG를 선택하세요. 두 버전 모두 macOS 14 이상이 필요합니다. DMG를 열고 Video Locator를 응용 프로그램 폴더에 넣으세요. 릴리스 페이지에서 SHA-256 체크섬을 확인할 수 있습니다. 앱은 애드혹 서명되었으며 Apple 공증은 받지 않았습니다.

## 스크롤로 탐색하고 미세 조정하기

동영상 위에 포인터를 두고 마우스 휠이나 트랙패드로 스크롤하면 앞뒤로 이동합니다. **Option (⌥)** 키를 누르면 이동 폭을 줄일 수 있습니다. 일반 미리보기와 확대 플레이어에서 모두 사용할 수 있습니다. 썸네일 위에서 스크롤하면 썸네일 목록이 움직입니다.

## 라이브러리, 태그 및 검색

폴더를 추가하고 동영상을 미리 본 뒤 원하는 프레임에 태그를 추가하세요. 두 빌드 모두 파일명과 태그로 검색할 수 있습니다. 선택 기능인 장면 검색에는 Apple Silicon이 필요합니다. Python 3.14를 설치하고 **Models & Runtimes**에서 모델을 선택한 다음 프레임 인덱스를 만드세요. SigLIP 2는 영어와 중국어 검색을 지원합니다. 태그와 인덱스는 라이브러리 폴더에 저장됩니다.

[빌드 안내](docs/BUILDING.md) · [라이선스 MIT](LICENSE)
