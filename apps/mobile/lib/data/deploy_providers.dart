class DeployProvider {
  const DeployProvider({
    required this.id,
    required this.name,
    required this.badge,
    required this.badgeEn,
    required this.costTag,
    required this.costTagEn,
    required this.summary,
    required this.summaryEn,
    required this.steps,
    required this.stepsEn,
    required this.deployUrl,
  });

  final String id;
  final String name;
  final String badge;
  final String badgeEn;
  final String costTag;
  final String costTagEn;
  final String summary;
  final String summaryEn;
  final List<String> steps;
  final List<String> stepsEn;
  final String deployUrl;

  String badgeFor(bool isEnglish) => isEnglish ? badgeEn : badge;
  String costTagFor(bool isEnglish) => isEnglish ? costTagEn : costTag;
  String summaryFor(bool isEnglish) => isEnglish ? summaryEn : summary;
  List<String> stepsFor(bool isEnglish) => isEnglish ? stepsEn : steps;
}

const kDeployProviders = <DeployProvider>[
  DeployProvider(
    id: 'railway',
    name: 'Railway',
    badge: '가성비 추천',
    badgeEn: 'Best Value',
    costTag: '월 \$1~3 (Hobby 크레딧 내)',
    costTagEn: '~\$1–3/mo (within Hobby credit)',
    summary: '슬립 없이 24시간 상시 실행. 볼륨 연결이 간편하고 지연시간이 낮습니다.',
    summaryEn:
        'Runs 24/7 with no cold sleep, easy volume setup, and low latency.',
    steps: [
      '아래 버튼으로 GitHub 저장소를 Railway에 배포합니다.',
      'Variables에 CLAUDE_PEERS_HUB_TOKEN = \${{secret(32)}} 를 추가합니다.',
      'Volumes에서 /data 경로 볼륨을 붙이고 도메인을 생성한 뒤 앱에 입력하세요.',
    ],
    stepsEn: [
      'Tap the button below to deploy the GitHub repository on Railway.',
      'In Variables, add CLAUDE_PEERS_HUB_TOKEN = \${{secret(32)}}.',
      'Attach a /data volume in Volumes, generate a domain, and enter both in the app.',
    ],
    deployUrl:
        'https://railway.com/new?repo=https://github.com/insightflo/peers-bridge',
  ),
  DeployProvider(
    id: 'zeabur',
    name: 'Zeabur',
    badge: '아시아 리전 · 완전 자동',
    badgeEn: 'Asia Regions · Fully Auto',
    costTag: '월 \$1~3 (도쿄 · 싱가포르)',
    costTagEn: '~\$1–3/mo (Tokyo · Singapore)',
    summary: 'GHCR 이미지로 10초 만에 기동되며 토큰 자동 생성·/data 볼륨·HTTPS가 한 번에 설정됩니다.',
    summaryEn:
        'Starts in ~10s from GHCR with auto-generated token, /data volume, and HTTPS included.',
    steps: [
      '버튼을 눌러 Zeabur 템플릿(zeabur.yaml)을 배포합니다.',
      '배포 완료 화면의 Credentials에서 자동 생성된 Hub Token과 도메인을 복사하세요.',
      '아래 "허브 연결" 탭에 주소와 토큰을 붙여넣으면 완료됩니다.',
    ],
    stepsEn: [
      'Tap the button below to deploy the Zeabur template (zeabur.yaml).',
      'Copy the auto-generated Hub Token and domain from the Credentials screen.',
      'Paste the URL and token into "Connect Hub" to finish.',
    ],
    deployUrl:
        'https://zeabur.com/templates?template=https://raw.githubusercontent.com/insightflo/peers-bridge/main/zeabur.yaml',
  ),
  DeployProvider(
    id: 'render',
    name: 'Render',
    badge: 'URL 1클릭 블루프린트',
    badgeEn: '1-Click Blueprint',
    costTag: '월 ~\$7.25 (Starter + 1GB)',
    costTagEn: '~\$7.25/mo (Starter + 1GB)',
    summary: 'render.yaml로 토큰·HTTPS·1GB 디스크까지 클릭 한 번에 자동 프로비저닝됩니다.',
    summaryEn:
        'render.yaml auto-provisions your token, HTTPS domain, and a 1GB persistent disk in one click.',
    steps: [
      '버튼을 눌러 Render Blueprint 배포를 시작합니다.',
      '배포 후 서비스의 Environment 탭에서 자동 생성된 CLAUDE_PEERS_HUB_TOKEN을 복사하세요.',
      '발급된 *.onrender.com 주소와 토큰을 앱에 입력합니다.',
    ],
    stepsEn: [
      'Tap the button below to start the Render Blueprint deployment.',
      'After deployment, copy the auto-generated CLAUDE_PEERS_HUB_TOKEN from the Environment tab.',
      'Enter your *.onrender.com URL and token in the app.',
    ],
    deployUrl:
        'https://render.com/deploy?repo=https://github.com/insightflo/peers-bridge',
  ),
  DeployProvider(
    id: 'koyeb',
    name: 'Koyeb',
    badge: 'GHCR 즉시 배포',
    badgeEn: 'Instant GHCR Deploy',
    costTag: '무료 체험 / 월 ~\$2.7+',
    costTagEn: 'Free Trial / ~\$2.7+/mo',
    summary: '빌드 대기 없이 GHCR Docker 이미지를 즉시 띄울 수 있습니다.',
    summaryEn:
        'Launches directly from the prebuilt GHCR Docker image with zero build wait.',
    steps: [
      '버튼을 누른 뒤 비어 있는 환경변수 CLAUDE_PEERS_HUB_TOKEN에 긴 랜덤 문자열(필수 · 미입력 시 보안상 기동 거부)을 입력하세요.',
      '영구 데이터 보존이 필요하면 /data 볼륨을 추가한 뒤 Deploy를 누릅니다.',
      '생성된 HTTPS 주소와 토큰을 앱에 입력하면 연결됩니다.',
    ],
    stepsEn: [
      'Tap the button and enter a strong random string for CLAUDE_PEERS_HUB_TOKEN (required — hub refuses to bind 0.0.0.0 without a token).',
      'Attach a /data volume for persistent storage, then click Deploy.',
      'Enter the generated HTTPS URL and token in the app to connect.',
    ],
    deployUrl:
        'https://app.koyeb.com/deploy?type=docker&name=peers-bridge&image=ghcr.io/insightflo/peers-bridge:latest&ports=7899;http;/&env%5BCLAUDE_PEERS_HOST%5D=0.0.0.0&env%5BCLAUDE_PEERS_DB%5D=/data/peers.db&env%5BCLAUDE_PEERS_ATTACHMENT_DIR%5D=/data/attachments&env%5BCLAUDE_PEERS_HUB_TOKEN%5D=',
  ),
  DeployProvider(
    id: 'clawcloud',
    name: 'ClawCloud Run',
    badge: '\$0 무료 크레딧',
    badgeEn: '\$0 Free Credit',
    costTag: '월 \$0 (GitHub 180일+ \$5 크레딧)',
    costTagEn: '\$0/mo (\$5 credit for 180d+ GitHub)',
    summary: 'GitHub 가입 180일 이상 계정이면 매달 \$5 크레딧으로 싱가포르/도쿄 리전에서 무료 운영할 수 있습니다.',
    summaryEn:
        'GitHub accounts 180+ days old receive \$5/mo in free credit — enough for 24/7 hosting in Singapore or Tokyo.',
    steps: [
      'ClawCloud Run → App Launchpad에서 이미지 ghcr.io/insightflo/peers-bridge:latest 를 입력합니다.',
      '포트 7899(Public Access ON), Local Storage /data, 환경변수 CLAUDE_PEERS_HUB_TOKEN을 지정하세요.',
      '발급된 HTTPS 주소와 토큰을 앱에 입력하면 24시간 무료 허브 완성!',
    ],
    stepsEn: [
      'Open ClawCloud Run → App Launchpad and enter image ghcr.io/insightflo/peers-bridge:latest.',
      'Set port 7899 (Public Access ON), Local Storage /data, and env var CLAUDE_PEERS_HUB_TOKEN.',
      'Enter the generated HTTPS URL and token in the app for a 24/7 free hub!',
    ],
    deployUrl: 'https://console.run.claw.cloud/',
  ),
];
