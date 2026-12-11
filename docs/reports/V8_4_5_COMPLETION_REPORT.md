# Virtual Fly Lab V8.4–8.5 완료 보고서

2026-12-12 · 브랜치 `v8.1-8.3` · [진행표](V8_PROGRESS.md) · [V8.1–8.3 보고서](V8_1_3_COMPLETION_REPORT.md)

**이번 보고서가 다루는 것은 V8.4(왕복 데이터 경로)와 V8.5(clock 협상)다.** V8.6(queue와 장애 처리)과 V8.7(장착 GUI)은 시작하지 않았으므로 V8 전체는 아직 완료가 아니다. 실제 게임 모듈은 만들지 않았다. 모듈은 fixture뿐이다.

## V8.4 왕복 데이터 경로

[`ExternalIONeuralPath.swift`](../../Sources/Bridge/ExternalIONeuralPath.swift), [`Coordinator+Neural.swift`](../../Sources/App/Coordinator+Neural.swift), [`ExternalIONeuralDiagnostics.swift`](../../Sources/Diagnostics/ExternalIONeuralDiagnostics.swift)

경로: fixture ObservationFrame → 감각 adapter → 기존 `MetalSim` 입력 → 기존 `SignalBuilder`/`BrainSignals` → ActionFrame → fixture endpoint(`fixture.loopback`, 프로세스 안, socket 없음).

### 채널 → 기존 입력 매핑

adapter는 sim에 이미 있는 입력에만 연결한다. 새 뉴런 매핑, gain, weight, shader, `SimParams`는 바꾸지 않았다. 기존 소스(커서, 창, FlyGym)와는 max로 합친다.

| 관측 채널 | 연결되는 기존 입력 |
|---|---|
| `loom_left`, `loom_right` | `MetalSim.loomL`/`loomR` (LC4/LPLC2, 기존 looming 경로) |
| `air_puff` | `MetalSim.airPuff` (Role.sens) |
| `touch` | `.touchGeneric` drive (`SensoryModel.touchSourceDrive` → `touch`) |
| `taste_sugar` | `.tasteSugar` drive (`SensoryModel.sugarTasteCurrent`) |
| `inject_neuron` + `inject_strength` | `MetalSim.stimulate`, capability `raw_neural_injection`이 있을 때만 |

- 매핑 표는 `ExternalIONeuralPath.swift` 머리말에 있다.
- 입력은 0…1 스칼라 하나(unit normalized)여야 한다. 단위나 범위가 맞지 않으면 `incompatible_channel`로 그 채널만 거절한다.
- **매핑이 없는 채널**(예: fixture의 `heading`)은 `unmapped_channel`로 거절한다. 필수 채널이 거절되면 bind가 실패한다. 선택 채널이 거절되면 그 채널을 담은 프레임이 거절된다.
- **raw injection capability.** `raw_neural_injection`은 V8.1 vocabulary와 schema에 이미 있었다. 새 이름은 만들지 않았다. capability가 없으면 두 채널은 `missing_capability`로 거절되고 상태는 바뀌지 않는다. 뉴런 index는 sim 크기 안, 정수여야 하고, 창은 1000 ms 이하다(안전 상한이며 sim 파라미터가 아니다). 주입은 `sim.stimulate` 한 번이며 `direct_neural` 사건으로 기록된다.
- **관측 규칙.** 모든 검사는 저장 전에 끝나므로 거절된 프레임은 아무것도 바꾸지 않는다. 거절 코드는 다음과 같다.
  - `wrong_session`, `stale_epoch`, `unknown_epoch`, `stale_seq`
  - `expired` (valid_until < 다음 tick), `future_tick`
  - `unsupported_timebase` (module의 clock_mode와 프레임 timebase가 맞지 않음; V8.5)
  - `not_attached`, `not_bound`, `invalid_frame` (엄격 decode 실패)
  - 가장 최근의 유효 프레임이 이전 관측 전체를 대체한다(슬롯 하나). 큐와 dedup은 V8.6 범위라 만들지 않았다.
  - valid_until이 지나거나 detach되면 입력은 즉시 0으로 돌아간다.
- **출력.** 설명자가 비신경 필드를 제외한 `ExternalIONeuralOutput` 필드의 snake_case 이름으로 선언한 action 채널만 `BrainSignals` 값으로 채운다.
  - 채워지는 채널은 `nervous`, `turn_bias`, `walk_drive`, `wing_drive`, `arousal`, `escape` 등이다. 채널 id가 소문자 identifier여야 해서 snake_case로 선언한다.
  - fixture의 `move`/`mode_switch`는 채우지 않는다. forward/turn을 게임 동작으로 바꾸지 않는다. `tempo`/`sleep`은 신경 출력이 아니라서 채우지 않는다.
  - 선언 범위가 decoder 범위보다 좁은 채널은 `incompatible_channel`로 제공하지 않는다.
  - 프레임은 `ExternalIOActionFrame.decode`를 거친다. 범위를 벗어난 값은 clamp하지 않고 `decoder_fault`로 프레임을 만들지 않는다.
  - 받는 쪽은 몸 출력 소유자(`ExternalIOSession.owner`)뿐이다. auxiliary는 `mode_violation`, 소유자가 아닌 module은 `not_owner`다.
  - 프레임은 가장 느린 선언 rate(`rate_hz`)에 맞춰 내보낸다(fixture는 30 Hz, 34 tick). 그 사이에 지나간 escape 펄스는 다음 프레임에 담는다.
  - 값은 `neural_tick`, `target_endpoint`, `decoder_version`(`signalbuilder-v1`), `expires_tick`, `action_id`(`act-<epoch>-<seq>`)와 함께 간다.
- **기록.** 경로가 tick 기준 기록(감각 입력 적용 tick, 주입, 출력 `neural_tick`/`action_id`)을 모듈마다 최대 2048개 보관한다.
- **모듈이 없을 때.** `external`이 `.zero`이고 `max(x, 0) == x`라서 기존 경로는 바뀌지 않는다. 아래 검사가 확인한다.

### fixture 변경

- `fixture.loopback`: 관측 `ramp`를 `loom_left`로 바꾸고 `loom_right`, `air_puff`, `touch`를 선택 채널로 추가했다. action으로 신경 채널 6개를 추가했다. 기존 `move`/`mode_switch`는 그대로다.
- `observation-loopback.json`의 채널 이름을 `loom_left`로 맞췄다. 인덱스가 같아서 mutation 36건은 그대로다.
- schema는 구조가 바뀌지 않았다. 호스트 쪽 의미를 `description`에 한 문장 추가했다.
- V8.2 view model 검사의 채널 수를 4에서 13으로 갱신했다.

### 기타 변경

- `SensoryModel.touchSourceDrive(strength:)`를 분리했다. 계산식은 같고 FlyGym backend와 adapter가 함께 쓴다.
- `Coordinator`가 `externalNeural`을 갖는다. `init`에 선택 인자 `externalIO`가 생겼고, 시험이 임시 registry를 넣는 데 쓴다.
- DIAGNOSTICS 전용 `advanceExternalIOQuantumForTesting(ticks:)`는 production의 `advanceNeuralQuantum`을 그대로 부른다.

## 검사

`--externaliotest`는 167 checks(이전 113, V8.4 54개), exit 0이다. seed `0x5EED1F1F`(기본), `0x1234`, `7`, `0xBEEF`, `99`에서 모두 0 실패였다.

| 항목 | 내용 |
|---|---|
| neural 경로 (V8-02) | 같은 fixture 관측(`loom_left` 0.8, 20 quantum)을 같은 seed의 연결 sim과 미연결 대조 sim에 실행한다. LC4/LPLC2 rate는 연결 98.2 Hz, 대조 0.05 Hz다. 디코드된 `nervous`가 오르고 `turnBias`가 대조보다 낮다(왼쪽 loom → 음수: 평균 −0.90 대 −0.27). giant fiber `escape`는 연결에서만 나온다. 프레임이 끝나면 활동이 줄어든다. |
| 기록 연결 | 감각 입력은 source_tick + 1(101)부터 적용된다. 첫 강한 출력(tick 220)은 그 뒤에 나온다. 모든 action 값은 sim의 motor lane 표본(`neural_tick`)과 같다. trace의 output 기록이 받은 프레임과 일치한다. |
| 범위 | 모든 action 값은 설명자의 범위와 choices 안에 있고, wire decode를 거친다. `move`/`mode_switch`는 채우지 않는다. 20개 프레임은 34 tick 이상 간격이다. |
| 대조 | 미연결 대조 2회는 membrane 상태와 신호가 같다. attached, bound, owner이지만 관측이 없는 실행도 대조와 membrane 상태가 같다. |
| 거절·무변경 | unmapped, 선언 안 된 채널, 만료, 다른 session, stale/duplicate seq, 미래 tick, 범위 밖, 미등록 module, 깨진 JSON, old/future epoch, timebase 불일치(wall_clock module의 sim_tick 프레임), capability 없는 injection, 잘못된 injection 인자. 모두 코드를 확인하고 저장 상태를 비교했다. |
| 출력 소유 | auxiliary가 action을 요구하면 `mode_violation`이고 받는 프레임이 없다. 소유자가 아니면 `not_owner`다. release 뒤와 detach 뒤에는 입력과 출력이 모두 멈춘다. |
| raw injection | capability가 있으면 `stimulate` 한 번이 들어가고 giant fiber가 발화한다. 없으면 같은 채널이 거절되고 요청 0, 발화 없음이다. 출하 fixture는 capability를 제공하지 않는다. |

회귀(`flygym-venv`는 이 worktree에 없어서 주 저장소의 것을 읽기 전용으로 썼다):

| flag | 결과 |
|---|---|
| `--simtest`, `--behaviortest`, `--gpucheck` | exit 0 (PASS, `GPUCHECK PASS`) |
| `--labtest` / `--bridgetest` / `--v4test` / `--v4timingtest` / `--worldeditortest` | exit 0: 191 / 102 / 18 / 5 / 117 checks |
| `--observationaudittest` / `--observetest` / `--registrytest` | exit 0: 23 / 43 / 70 checks |
| `--eventwindowtest` / `--timelinetest` / `--explaintest` | exit 0: 82 / 73 / 44 checks |
| Python unit (`unittest discover -s tests/unit`) | 95 tests OK, exit 0 |

`./build.sh`는 경고 0건이다.

## V8-02 대응

| ID | 상태 |
|---|---|
| V8-02 neural 왕복 | PASS (headless). 연결/미연결 대조, 감각/신경/출력 기록의 tick 연결, decoder 범위 |
| V8-01, V8-06 | 이번 변경 후에도 `--externaliotest`가 PASS |
| V8-03, 04, 05 | V8.6/8.7 범위. 미착수 |

## 한계·위험

- **GUI 미확인.** 이번 단계는 headless만 다룬다. UI는 바뀌지 않았고, 앱에는 fixture endpoint를 잇는 연결이 없다(V8.7).
- **wall_clock 프레임.** V8.4는 거절했고 V8.5에서 interactive 한정으로 받는다(아래).
- **큐 없음.** 슬롯 하나, 최신 우선이다. 중복 제거, 느린 peer, 영상 전송은 V8.6 범위다.
- **auxiliary 관측.** 시험용으로만 확인했다(lockstep auxiliary 변형 설명자). 출하 auxiliary fixture(`intensity`, wall_clock)는 매핑 없는 필수 채널 때문에 bind가 거절된다.
- **출력 주기.** 렌더 프레임(60 Hz 명목) 기준 호출을 `rate_hz`로 간격만 제한한다. 정확한 주기 보장은 아니다.
- 같은 seed에서 GPU 실행은 재현된다. 대조 비교는 이 사실에 기대고, 검사가 대조 2회 동일성으로 확인한다.

## 재실행

`./build.sh && ./ThongpariFlyNeuronSim --externaliotest [--seed N]`. rollback은 `Sources/Bridge/ExternalIONeuralPath.swift`, `Sources/Diagnostics/ExternalIONeuralDiagnostics.swift` 삭제와 위 "기타 변경", fixture 변경의 되돌림이다.

## V8.5 clock 협상

[`ExternalIOSession.swift`](../../Sources/Bridge/ExternalIOSession.swift), [`ExternalIONeuralPath.swift`](../../Sources/Bridge/ExternalIONeuralPath.swift), [`LabWindow+Modules.swift`](../../Sources/Lab/LabWindow+Modules.swift), [`ExternalIOClockDiagnostics.swift`](../../Sources/Diagnostics/ExternalIOClockDiagnostics.swift)

### 규칙

- **실행의 clock class는 V4 `LabSessionMode`를 그대로 쓴다.** `.deterministic`(lockstep, tick 정확)과 `.interactive`다. 별도 개념을 만들지 않았다. `ExternalIOSession.runMode`가 이를 담고, `Coordinator`가 V4 세션을 시작하는 두 곳(`startDeterministicSession`, `beginInteractiveSession`)에서 `enterRunMode`를 부른다.
- **clocked peer.** 관측 채널을 하나 이상 선언했거나 external_environment라서 몸 출력을 가질 수 있는 모듈이다. sim/body에 영향을 줄 수 없는 모듈(채널 없는 auxiliary)은 clock 검사 대상이 아니다.
- **deterministic 시작 거절.** `enterRunMode(.deterministic)`는 attached/ready/running/draining 상태이거나 몸 출력을 가진 wall_clock clocked peer가 있으면 `clock_mismatch`로 거절한다. 거절 시 run mode, lifecycle, 출력 소유자는 그대로다. `startDeterministicSession`은 FlyGym 능력 검사 뒤, 상태를 바꾸기 전에 이 검사를 한다.
- **deterministic 중 wall_clock attach 거절.** 같은 코드 `clock_mismatch`다. 조용히 interactive로 내리지 않는다. 이 검사는 `attach`뿐 아니라 `transition(…, to: .attached)`에도 걸린다(lifecycle 전이 한 곳). 모듈은 `validated`에 남는다. `ExternalIONeuralPath.bind`에도 같은 방어 검사가 있다.
- **interactive**는 두 clock mode를 모두 받는다. deterministic으로 돌아가려면 wall_clock peer를 detach해야 한다.
- **wall_clock 프레임.** module의 `clock_mode`와 프레임 timebase가 맞아야 한다(lockstep→`sim_tick`, wall_clock→`wall_clock`). lockstep module의 wall 프레임은 decode에서(V8.1), wall_clock module의 `sim_tick` 프레임은 `unsupported_timebase`로 거절된다.
  - `source_tick`과 `valid_until`은 **peer 시계의 정수 ms**다. V8.1은 이를 "timebase 단위"라고만 했고 wall_clock 단위는 정의하지 않았다. 최소 규칙으로 위와 같이 정했고 schema 설명과 코드 머리말에 적었다.
  - peer source time은 sim tick으로 읽거나 sim 시계와 비교하지 않는다(`future_tick` 검사 없음). 호스트가 찍는 `receive_monotonic_time`(초, `hostClock` = `ProcessInfo.systemUptime`)과 별개로 기록한다.
  - 만료 = receive_monotonic_time + (`valid_until − source_tick`)/1000 초, 경계 포함. submit 때(`expired`)와 매 apply 때 검사한다.
  - 프레임은 받은 뒤 호스트의 다음 tick에 적용한다. trace의 sensory 기록 `tick`이 적용된 sim tick이고, `clock`에 peer source time, 호스트 receive 시간, 호스트 만료 시각이 따로 들어간다. lockstep 프레임은 `clock`이 nil이라 V8.4 기록과 같다.
  - seq/epoch/session 검사는 그대로다.
  - raw injection은 sim tick 기준이라 wall_clock module에는 제공하지 않는다(bind에서 `unsupported_timebase`).
- **노출.** `ExternalIOSession.clockStatus()`(run mode, deterministic을 막는 wall_clock peer)가 view model(`runClock`, `deterministicBlockedBy`, 모듈별 `clockMode`)로 가고, World 페이지 "외부 모듈" 섹션에 한 줄(`Clock: …` / `시계: …`)로 나온다. 모듈이 하나도 없으면 줄을 만들지 않아 기존 문구가 같다.

### 검사

`--externaliotest` 205 checks(이전 167, V8.5 신규 38개 외 V8.4의 wall_clock 거절 1건을 timebase 불일치 검사로 교체), exit 0. 검사는 실제 `MetalSim`을 쓰고 호스트 시계만 주입한다.

| 항목 | 내용 |
|---|---|
| deterministic 시작 거절 | wall_clock peer가 attached이면 `clock_mismatch`, run mode·lifecycle·소유자 digest 불변. wall_clock 출력 소유자도 막는다. peer를 detach하면 시작된다. lockstep peer만 있거나 모듈이 없으면 시작된다. |
| deterministic 중 attach | wall_clock 모듈(auxiliary, external_environment)과 `transition(.attached)`가 모두 거절되고 `validated`에 남는다. lockstep과 영향 없는 wall_clock 모듈은 attach된다. interactive로 돌아가면 attach되고, 그 상태에서 deterministic 진입은 다시 거절된다. |
| interactive wall 프레임 | source_tick 5,000,000(sim은 100 tick 근처)인 프레임이 받아진다. 같은 숫자의 lockstep 프레임은 `future_tick`으로 거절(대조). 적용 tick = 받은 시점 sim tick + 1, source/receive/host 만료가 따로 기록된다. peer가 보낸 `receive_monotonic_time`은 무시된다. |
| 호스트 시간 만료 | sim이 200 tick 가도 호스트 시계가 안 움직이면 입력이 유지된다. 호스트 시계가 만료 시각과 같을 때는 유지, 한 ulp 지나면 다음 tick에 제거된다. 이미 만료된 프레임과 유효 기간 0 프레임은 `expired`. |
| 순서·무변경 | stale/old seq, 다른 session, old/future epoch, 범위 밖 값, timebase 불일치가 코드와 함께 거절되고 저장 상태가 같다. |
| 같은 입력, 다른 시계 | wall 프레임과 같은 길이의 lockstep 프레임이 같은 membrane 상태를 만든다. |
| lockstep 회귀 | 같은 lockstep 실행을 interactive와 deterministic run에서 돌려 membrane, trace, action frame이 같다. lockstep trace의 `clock`은 모두 nil. V8.4의 기존 54개 검사는 기대값 변경 없이 통과한다(교체한 1건 제외). |
| 변이 확인 | deterministic 거절과 호스트 만료 검사를 임시로 꺼서 빌드하면 5개 검사가 실패했다. 원복 후 통과. |

회귀 결과는 아래 표를 참고한다.

| flag | 결과 (V8.5 변경 후) |
|---|---|
| `./build.sh` | exit 0, 경고 0건 |
| `--externaliotest` | exit 0, 205 checks |
| `--simtest`, `--behaviortest`, `--gpucheck` | exit 0 (PASS, `ALL BEHAVIOR TESTS PASS`, `GPUCHECK PASS`) |
| `--labtest` / `--bridgetest` / `--v4test` / `--v4timingtest` / `--worldeditortest` | exit 0: 191 / 102 / 18 / 5 / 117 checks |
| `--observationaudittest` / `--observetest` / `--registrytest` | exit 0: 23 / 43 / 70 checks |
| `--eventwindowtest` / `--timelinetest` / `--explaintest` | exit 0: 82 / 73 / 44 checks |
| Python unit (`unittest discover -s tests/unit`, 주 저장소 venv 읽기 전용) | exit 0 (95 tests OK) |

### V8.5 한계·위험

- **GUI 미확인.** World 페이지의 clock 줄은 컴파일과 view model 텍스트 검사만 했다. 실제 창은 열지 않았다.
- **`startDeterministicSession`의 연결은 소스 순서 검사만 있다.** 실제 호출은 FlyGym 연결이 필요해서 headless로 돌리지 못했다. 세션 수준 동작은 위 검사가 확인한다.
- **deterministic은 앱 안에서 되돌아가지 않는다**(V4 기존 동작: `deterministicEnabled`가 다시 꺼지지 않음). `beginInteractiveSession`은 `enterRunMode(.interactive)`를 부르지만 UI에서 deterministic→interactive로 가는 경로는 아직 없다.
- **wall_clock 입력 해상도.** 만료는 neural quantum 단위로 검사한다(lockstep 감각 입력과 같다).
- **호스트 시계 stamp.** 실제 transport가 없어서 `receive_monotonic_time`을 찍는 곳은 시험뿐이다. 운영 기본 시계는 `ProcessInfo.systemUptime`으로 문서화했다. V8.6/8.7이 이를 따라야 한다.
- **valid_until 상한 없음**(lockstep과 동일). 큰 유효 기간은 입력을 오래 붙들 수 있고, V8.6 queue/장애 처리의 범위로 남겼다.
- 큐, 중복 제거, 느린 peer, 영상 전송은 V8.6; 장착 GUI와 detach barrier는 V8.7이다.

### V8 대응 (V8.5 이후)

| ID | 상태 |
|---|---|
| V8-02 neural 왕복 | PASS (headless, V8.4) |
| V8-01, V8-06 | 이번 변경 후에도 `--externaliotest`가 PASS |
| V8-03, 04, 05 | V8.6/8.7 범위. 미착수 |
