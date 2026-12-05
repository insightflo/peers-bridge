class DeployProvider {
  const DeployProvider({
    required this.id,
    required this.name,
    required this.badge,
    required this.costTag,
    required this.summary,
    required this.steps,
    required this.deployUrl,
  });

  final String id;
  final String name;
  final String badge;
  final String costTag;
  final String summary;
  final List<String> steps;
  final String deployUrl;
}

const kDeployProviders = <DeployProvider>[
  DeployProvider(
    id: 'railway',
    name: 'Railway',
    badge: '가성비 추천',
    costTag: '월 \$1~3 (Hobby 크레딧 내)',
    summary: '슬립 없이 24시간 상시 실행. 볼륨 연결이 간편하고 지연시간이 낮습니다.',
    steps: [
      '아래 버튼으로 GitHub 저장소를 Railway에 배포합니다.',
      'Variables에 CLAUDE_PEERS_HUB_TOKEN = \${{secret(32)}} 를 추가합니다.',
      'Volumes에서 /data 경로 볼륨을 붙이고 도메인을 생성한 뒤 앱에 입력하세요.',
    ],
    deployUrl:
        'https://railway.com/new?repo=https://github.com/insightflo/peers-bridge',
  ),
  DeployProvider(
    id: 'zeabur',
    name: 'Zeabur',
    badge: '아시아 리전 · 완전 자동',
    costTag: '월 \$1~3 (도쿄 · 싱가포르)',
    summary: 'GHCR 이미지로 10초 만에 기동되며 토큰 자동 생성·/data 볼륨·HTTPS가 한 번에 설정됩니다.',
    steps: [
      '버튼을 눌러 Zeabur 템플릿(zeabur.yaml)을 배포합니다.',
      '배포 완료 화면의 Credentials에서 자동 생성된 Hub Token과 도메인을 복사하세요.',
      '아래 "기존 허브 연결"에 주소와 토큰을 붙여넣으면 완료됩니다.',
    ],
    deployUrl:
        'https://zeabur.com/templates?template=https://raw.githubusercontent.com/insightflo/peers-bridge/main/zeabur.yaml',
  ),
  DeployProvider(
    id: 'render',
    name: 'Render',
    badge: 'URL 1클릭 블루프린트',
    costTag: '월 ~\$7.25 (Starter + 1GB)',
    summary: 'render.yaml로 토큰·HTTPS·1GB 디스크까지 클릭 한 번에 자동 프로비저닝됩니다.',
    steps: [
      '버튼을 눌러 Render Blueprint 배포를 시작합니다.',
      '배포 후 서비스의 Environment 탭에서 자동 생성된 CLAUDE_PEERS_HUB_TOKEN을 복사하세요.',
      '발급된 *.onrender.com 주소와 토큰을 앱에 입력합니다.',
    ],
    deployUrl:
        'https://render.com/deploy?repo=https://github.com/insightflo/peers-bridge',
  ),
  DeployProvider(
    id: 'koyeb',
    name: 'Koyeb',
    badge: 'GHCR 즉시 배포',
    costTag: '무료 체험 / 월 ~\$2.7+',
    summary: '빌드 대기 없이 GHCR Docker 이미지를 즉시 띄울 수 있습니다.',
    steps: [
      '버튼을 누른 뒤 환경변수 CLAUDE_PEERS_HUB_TOKEN 값을 긴 랜덤 문자열로 바꾸세요.',
      '영구 데이터 보존이 필요하면 /data 볼륨을 추가한 뒤 Deploy를 누릅니다.',
      '생성된 HTTPS 주소와 토큰을 앱에 입력하면 연결됩니다.',
    ],
    deployUrl:
        'https://app.koyeb.com/deploy?type=docker&name=peers-bridge&image=ghcr.io/insightflo/peers-bridge:latest&ports=7899;http;/&env%5BCLAUDE_PEERS_HOST%5D=0.0.0.0&env%5BCLAUDE_PEERS_DB%5D=/data/peers.db&env%5BCLAUDE_PEERS_ATTACHMENT_DIR%5D=/data/attachments&env%5BCLAUDE_PEERS_HUB_TOKEN%5D=change-me-to-a-long-random-token',
  ),
  DeployProvider(
    id: 'clawcloud',
    name: 'ClawCloud Run',
    badge: '\$0 무료 크레딧',
    costTag: '월 \$0 (GitHub 180일+ \$5 크레딧)',
    summary: 'GitHub 가입 180일 이상 계정이면 매달 \$5 크레딧으로 싱가포르/도쿄 리전에서 무료 운영할 수 있습니다.',
    steps: [
      'ClawCloud Run → App Launchpad에서 이미지 ghcr.io/insightflo/peers-bridge:latest 를 입력합니다.',
      '포트 7899(Public Access ON), Local Storage /data, 환경변수 CLAUDE_PEERS_HUB_TOKEN을 지정하세요.',
      '발급된 HTTPS 주소와 토큰을 앱에 입력하면 24시간 무료 허브 완성!',
    ],
    deployUrl: 'https://console.run.claw.cloud/',
  ),
];
