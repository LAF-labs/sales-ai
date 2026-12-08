#!/usr/bin/env bash
# 임시 Postgres에 스키마를 올리고, 응용 코드의 통합 시험을 그 DB에 대고 돌린다.
# 사용: db/tests/with_db.sh node --test "packages/*/test/*.int.ts"
# 시험에 넘기는 환경 변수:
#   SALES_AI_TEST_DB_URL         app_rw 로그인(it_api)
#   SALES_AI_TEST_ANALYTICS_URL  app_analytics 로그인(it_chat)
#   SALES_AI_TEST_DISPATCH_URL   app_dispatch 로그인(it_dispatch, 작업 큐)
#   SALES_AI_TEST_PLATFORM_URL   app_platform 로그인(it_platform, 프롬프트·질문·팩 등록)
#   SALES_AI_TEST_ADMIN_URL      슈퍼유저(시험 자료를 넣을 때만)
#   SALES_AI_TEST_CTX_KEY        "<번호>:<16진 비밀>" 시험용 서명 키
set -euo pipefail
source "$(dirname "$0")/lib/cluster.sh"

apply_schema >/dev/null
SECRET="$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')"
$PSQL -o /dev/null <<SQL
create role it_api  login in role app_rw;
create role it_chat login in role app_analytics;
create role it_dispatch login in role app_dispatch;
create role it_platform login in role app_platform;
-- 분석 연결의 임시 파일 상한(슈퍼유저만 걸 수 있다. 운영에서도 같은 설정을 로그인 역할에 건다)
alter role it_chat set temp_file_limit = '64MB';
insert into app.context_key (id, secret) values (7, decode('$SECRET', 'hex'));
SQL

HOST_ENC="${WORK//\//%2F}"
url() { echo "postgresql://$1@/sales_ai_test?host=$HOST_ENC&port=$PORT"; }
export SALES_AI_TEST_DB_URL="$(url it_api)"
export SALES_AI_TEST_ANALYTICS_URL="$(url it_chat)"
export SALES_AI_TEST_DISPATCH_URL="$(url it_dispatch)"
export SALES_AI_TEST_PLATFORM_URL="$(url it_platform)"
export SALES_AI_TEST_ADMIN_URL="$(url postgres)"
export SALES_AI_TEST_CTX_KEY="7:$SECRET"

"$@"
