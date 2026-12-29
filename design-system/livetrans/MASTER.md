# LiveTrans 디자인 시스템

LiveTrans 전체 화면(macOS·iOS 공용 15개 파일)의 기준이다.
공용 토큰과 최소 스타일 헬퍼는 `LiveTrans/DesignTokens.swift`에 정의되어 있으며, 모든 화면이 이를 공유한다.

## 스타일 방향 — Warm Editorial Studio ("화지와 먹, 그리고 딥 파인 틸")

- 장시간 다국어 회의를 읽어도 눈이 편안한 **화지 아이보리(라이트) / 웜 옵시디언(다크)** 바탕의 2열 대역본 리딩 스튜디오.
- 그림자·그라데이션·장식 카드 없음. 구조는 1px 웜 괘선(`Palette.rule`)과 여백·타이포 위계로만 나눈다.
- 색은 정보를 나타낼 때만 절제해 쓴다: **Deep Pine Teal**(보정본·확정·주요 CTA·포커스), **Warm Amber Ochre**(1차 번역·AI 제안·검토 전 상태), **Vermilion Ink**(실시간 "듣는 중"·중지·녹음 진행/오류).

## 컬러 팔레트 (`Palette` — `LiveTrans/DesignTokens.swift`)

| 역할 | 토큰 | 라이트 | 다크 | 쓰임 |
|---|---|---|---|---|
| Primary (Deep Pine Teal) | `primary` | `#0F6A5F` oklch(47.5% 0.088 176) | `#5EC7B6` oklch(77.5% 0.095 174) | 보정본 글자, 시작 CTA, 활성 포커스, 선택 문단 인덱스 바, 근거 칩 |
| Background (Washi / Obsidian) | `background` | `#F4F1EA` oklch(95.6% 0.010 85) | `#141412` oklch(18.8% 0.004 85) | 툴바·열 머리·하단 상태바·시트 크롬 바탕 |
| Surface (Reading Paper) | `surface` | `#FAF8F3` oklch(98.0% 0.007 85) | `#1B1B18` oklch(22.0% 0.005 85) | 본문 읽기 영역·폼 내부 표면 (순백·순흑 배제) |
| Surface Elevated | `surfaceElevated` | `#EFECE3` oklch(94.1% 0.012 85) | `#252420` oklch(26.2% 0.007 82) | 화자/출처 태그, 근거 인용 칩, 보조 배너 |
| Foreground (Sumi Ink) | `foreground` | `#1C1B18` oklch(21.5% 0.006 80) | `#ECE9E1` oklch(93.4% 0.010 85) | 원문 본문, 주요 텍스트 |
| Muted Foreground | `mutedForeground` | `#5E5B52` oklch(47.2% 0.013 85) | `#A19C90` oklch(69.5% 0.014 82) | 번역 중, 전사 중, 빈 화면 안내, 보조 문구 |
| Rule (Border) | `rule` | `#DFD9CE` oklch(88.2% 0.014 82) | `#312F29` oklch(30.8% 0.009 80) | 가운데 세로 괘선, 가로 구분선, hairline 태그 테두리 |
| Draft (Amber Ochre) | `draft` | `#9E4F0E` oklch(49.5% 0.125 52) | `#EAA952` oklch(78.0% 0.130 70) | 1차 번역 글자와 점선 밑줄, AI 제안 배지, 번역 만료 안내 |
| OnAir (Vermilion Ink) | `onAir` | `#C23626` oklch(52.0% 0.175 28) | `#F07264` oklch(70.5% 0.155 27) | 실시간 "듣는 중" 표시등·중지 버튼·녹음 진행/오류 표시 |

글자색 대비(읽기 영역 / 크롬 바탕 기준): 라이트·다크 모두 최저 5.5:1 이상.
번역 단계: 번역 중 = `mutedForeground`("번역 중…" 문구), 1차 번역 = `draft` + 점선 밑줄, 보정본 = `primary`(밑줄 없음).
색을 구분하지 못해도 문구와 밑줄로 단계를 알 수 있다.

## 타이포그래피 (`Typography` — `LiveTrans/DesignTokens.swift`)

| 역할 | 서체 | 크기 |
|---|---|---|
| 제목·열 머리·시트 섹션 헤더 | 시스템 세리프(New York) → Hiragino Mincho ProN W6 → AppleMyungjo | 13 semibold (섹션 12, tracking +0.3pt) |
| 원문 본문 | 시스템 산세리프(SF) → Hiragino Sans / Apple SD Gothic Neo | 15, 행간 +6 |
| 번역 본문 | 같은 산세리프, 한 단계 크게 | 17, 행간 +5 |
| 표시("듣는 중") — `Typography.label` | 같은 산세리프 | 13 medium |
| 보조(상태 줄, 범례) — `Typography.caption` | 같은 산세리프 | 12 |
| 메타(날짜·시각·출처·화자·근거 번호) — `Typography.meta` | 같은 산세리프 + `monospacedDigit` | 12 medium |

세리프는 대체 글꼴을 직접 지정한다. 지정하지 않으면 한자는 명조, 가나 일부는 고딕으로 섞인다.

## 레이아웃 및 공용 패턴

- **메인 툴바(macOS 3그룹)**: 좌측(언어 선택·오디오 소스), 중앙(검색·파일 가져오기·녹음·메모·요약/회의록·내보내기·플로팅), 우측(원문 복사·시작(틸)/중지(주홍) 강조 CTA).
- **2열 대역본**: 본문 최대 폭 1080pt, 열 좌우 여백 24pt, 문단 위아래 14pt. 좁은 폭(600pt 미만)은 원문 위·번역 아래 스택.
- **화자·출처·근거 칩**: `.editorialTag(...)`로 통일. 선택 문단은 좌측 막대 대신 상·하단 1px `primary 35%` 괘선 + 옅은 틸 배경, 보정 전사는 `교정` 메타 라벨로 표시한다.
- **시트·폼 크롬**: 모든 보조 시트/폼은 `.editorialSheetChrome()`으로 바탕(`background`)과 강조색(`primary`)을 맞추고, 섹션 헤더는 `editorialSectionHeader(...)`로 세리프 12pt로 통일한다.
- **모션(`Motion` — `LiveTrans/DesignTokens.swift`)**: UI 전환은 300ms 이내(`snappy` / `gentle`), 모든 모션은 `accessibilityReduceMotion`을 존중하며 커스텀 버튼은 `EditorialPressButtonStyle`로 프레스 피드백을 제공한다.
- **AI 제안 상태**: 검토 전 제안(요약/회의록 제안, 수정 제안, 재전사 초안)은 `.editorialStatusBadge(color: Palette.draft)`로 확정 편집본과 구분한다.

## 금지

- 보라 그라데이션, 같은 카드 반복, 그림자 장식
- 대비 4.5:1 미만 글자색, 색만으로 상태 전달(문구·밑줄·범례를 함께 둔다)
- 이모지 아이콘(SF Symbols 사용)
- 순백 `#FFFFFF`·순흑 `#000000` 바탕, 시스템 기본 `Color.accentColor`/`.red` 혼용
- 정보가 없는 장식 움직임(깜빡이는 라이브 점 등)
