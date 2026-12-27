# birthkeeper — 만든 날짜를 지키는 폴더 보관

[English README](README.md)

`ditto`·`cp -p`·zip·`hdiutil create -srcfolder`는 모두 파일의 **만든 날짜(birth time)를 수정 날짜로 바꿔 버린다**. Finder 복사와 Time Machine 정도만 지킨다(Time Machine은 시각이 최대 수십 ns 어긋난다). birthkeeper는 `ditto`로 복사한 뒤 원본의 만든 날짜를 `setattrlist`로 다시 써 넣고, 결과를 검사한다.

작은 파일이 많은 폴더를 외장 HDD에 보관할 때 쓴다. 폴더를 APFS sparse image 파일 하나로 묶으면 HDD는 파일 수천 개 대신 큰 파일 하나를 쓰게 된다. 이미지는 SSD에서 만들고 다 만든 뒤 HDD로 옮기면 HDD 쪽은 순차 쓰기 한 번으로 끝난다.

## 명령

```sh
birthkeeper pack    <폴더> <이름.sparseimage> [--via <임시 폴더>] [--verify-content]
birthkeeper unpack  <이름.sparseimage> <넣을 곳> [--merge]
birthkeeper mount   <이름.sparseimage> [--shadow [<파일>]] [--verify]
birthkeeper unmount <이름.sparseimage> [--rm-shadow]
birthkeeper restore <원본> <사본>
birthkeeper verify  <원본> <사본> [--verify-content]
```

- `pack`: 새 이미지 만들기 → `ditto` 복사 → 만든 날짜 복원 → 검사 → compact → 잠금
- `unpack`: 읽기 전용으로 붙여 꺼내기 → 만든 날짜 복원 → 검사
- `mount`: 이미지를 Finder에 바로 마운트(`--shadow`를 붙이면 원본은 안 건드리고 로컬 섀도우 파일에 변경분만 써서 읽기·쓰기로 열기)
- `unmount`: `hdiutil info`로 마운트된 이미지를 찾아 추출(`--rm-shadow`를 붙이면 연결된 섀도우 파일도 함께 삭제)
- `restore`: 이미 있는 사본에 원본의 만든 날짜만 다시 써 넣기
- `verify`: 비교만 한다(다른 것이 있으면 exit 1)


- `pack`은 원본을 지우지 않는다. 검사에 실패하면 이미지는 남기고 오류로 끝난다.
- `pack` 만드는 곳 두 가지:
  - `--via` 없음: 이미지를 최종 위치(예: HDD)에 바로 만든다. 임시 공간이 필요 없다.
  - `--via <임시 폴더>`: 임시 폴더(예: 내장 SSD)에서 만들고 검사한 뒤 파일 하나로 최종 위치에 복사하고, 크기가 같은지 확인한 다음 임시 이미지를 지운다. HDD는 순차 쓰기 한 번만 한다. 임시 폴더에 폴더 크기만큼 빈 공간이 필요하다.
- `pack`의 기본 검사는 메타데이터만 본다(`verify`와 같다). `--verify-content`를 붙이면 모든 파일을 원본과 바이트 단위로 비교하고(캐시를 거치지 않는다), `--via`일 때는 최종 사본도 임시 이미지와 바이트 단위로 비교해서 정말 최종 디스크에서 읽은 값으로 확인한다. 검사가 실패하면 이미지는 남긴다.
- `unpack` 넣을 곳에 같은 이름 폴더가 이미 있으면:
  - 기본: 아무것도 하지 않고 멈춘다.
  - `--merge`: 있는 폴더에 더해 넣는다. **덮어쓰지 않는다.** ① 없는 파일은 복사 ② 같은 경로에 내용까지 같은 파일은 그대로 둔다 ③ 같은 경로인데 내용이 다르면 이미지 쪽을 `이름 (from archive).확장자`(이미 있으면 `(from archive 2)` …)로 옆에 둔다. 넣을 곳에만 있는 파일은 건드리지 않는다. 새로 넣은 파일과 폴더는 메타데이터까지 모두 옮기고 끝에 이미지와 비교한다(원래 있던 것은 비교하지 않는다). 처리 결과와 `(from archive)` 목록을 출력한다.
- `mount <이미지> --shadow [<파일>] [--verify]`: 잠긴 이미지라도 원본을 전혀 건드리지 않고 **읽기·쓰기**로 마운트한다(기본은 `-noverify`, `--verify`를 붙이면 `hdiutil` 검증 수행). 모든 쓰기·캐시는 로컬 섀도우 파일(생략 시 `~/Library/Caches/birthkeeper/<이름>.shadow`)에 기록되며, 섀도우 파일이 이미 있으면 거기에 이어서 붙는다. Final Cut Pro처럼 쓰기 권한이 있어야 열리는 라이브러리를 잠깐 열어 볼 때 쓴다. 다 쓴 뒤 `unmount <이미지> --rm-shadow`로 추출과 섀도우 삭제를 한 번에 끝낼 수 있다(`--rm-shadow`가 없으면 섀도우 파일은 남긴다).
- `pack`은 다 만든 이미지를 **잠근다**(Finder 「잠금」, `chflags uchg`). 잠긴 이미지는 더블클릭해도 **읽기 전용**으로 열려 실수로 바뀌지 않는다(잠그지 않은 sparseimage는 더블클릭하면 읽기·쓰기로 열린다). 안에 더 넣을 때만 `chflags nouchg <이미지>`로 푼다.

## 검사하는 것

`verify`는 기본으로 **파일 내용은 읽지 않는다**(메타데이터만, 빠름). `--verify-content`를 붙이면 모든 파일을 바이트 단위로 비교하고, 이때 캐시(F_NOCACHE)를 거치지 않아 방금 쓴 파일도 디스크에서 다시 읽는다. 원본을 지우기 전 마지막 확인에 쓴다.

파일·폴더·링크 종류, 크기, 권한, 수정 날짜(초 단위, HFS+ 기준), **만든 날짜**(초 단위), Finder의 추가된 날짜, 사용자 플래그(숨김·잠금 등), 확장 속성 이름(Finder 태그 등), ACL, 빠진 것·남는 것. 폴더의 수정 날짜는 안에 파일을 쓰는 동안 바뀌므로 보지 않는다.

## 엣지 케이스

- `ditto`는 있는 폴더에 합칠 때 같은 이름 파일을 경고 없이 덮어쓴다. 그래서 `--merge`는 파일마다 `copyfile`로 복사하고 덮어쓰지 않는다.
- `ditto`는 심볼릭 링크의 수정 날짜를 지키지 않는다. `restore`가 링크의 수정 날짜도 다시 쓴다.
- 만든 날짜보다 옛날의 수정 날짜를 쓰면 만든 날짜도 같이 내려간다. 그래서 수정 날짜를 항상 먼저 쓴다.
- macOS는 사본에 `com.apple.provenance`를 붙인다. `verify`는 이것을 차이로 보지 않는다. 시스템이 붙이는 `tracked` 플래그도 마찬가지다.
- 잠긴 항목은 날짜와 ACL을 바꿀 수 없다. 그래서 사본의 잠금을 잠깐 풀고 쓴 뒤 다시 잠근다.
- `ditto`는 삭제를 막는 ACL이 있는 파일에서 멈춘다. 그래서 ACL은 빼고 복사한 뒤 마지막에 붙인다.
- 하드 링크는 따로따로인 파일로 복사된다(Finder도 같다).
- HFS+는 시각을 초 단위로만(2040년 2월까지) 저장하고 APFS는 ns 단위로 저장한다. 그래서 `verify`는 초 단위로 비교한다.

## 측정

MacBook Air(M5), 내장 SSD → 3.5인치 USB HDD(HFS+), `pack` 기본 검사. 시간은 명령 전체 시간이다.

| 폴더 | 방법 | 시간 | HDD 읽기 | HDD 쓰기 |
|---|---|---|---|---|
| 4.5GB, 작은 파일 91,739개 | `ditto` (만든 날짜 잃음) | 149초 | 2,714 | 124,490 |
| | Finder 복사 | 193초 | 2,623 | 148,272 |
| | birthkeeper, HDD에 바로 | 334초 | 94,747 | 144,086 |
| | birthkeeper `--via` 내장 SSD | 202초 | 61 | 38,153 |
| 21.8GB, 파일 16,008개 (음원 라이브러리) | `ditto` (만든 날짜 잃음) | 568초 | 835 | 177,724 |
| | Finder 복사 | 675초 | 6,209 | 291,710 |
| | birthkeeper, HDD에 바로 | 814초 | 60,717 | 227,517 |
| | birthkeeper `--via` 내장 SSD | 621초 | 434 | 167,498 |

그냥 복사는 HDD에 파일을 낱개로 두고 아무것도 검사하지 않는다. birthkeeper의 시간에는 날짜 복원·검사·이미지 compact가 들어 있고, `--via`는 SSD에서 먼저 만든 뒤 HDD로 옮기는 시간까지 들어 있다.

HDD 위에서 바로 만들면 이미지 안 APFS가 파일마다 관리 정보를 읽고 고치므로 헤드 이동이 많다. `--via`면 HDD는 다 만든 이미지를 순차로 한 번 받기만 해서 읽기가 거의 없다.

## 설치

```sh
swiftc -O -o birthkeeper birthkeeper.swift
```

Xcode 명령행 도구만 있으면 된다. 전체 시험(zsh 필요, 임시 폴더 안에서만 동작)은 `tests/roundtrip.sh`.

## 라이선스

MIT
