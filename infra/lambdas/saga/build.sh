#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

rm -rf vendor .bundle dist
mkdir -p dist

docker run --rm --platform linux/amd64 \
  --user "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/var/task -w /var/task \
  public.ecr.aws/sam/build-ruby3.3:latest \
  bash -c 'bundle config set --local path vendor/bundle &&
           bundle config set --local deployment true &&
           bundle install &&
           bundle exec ruby -c handler.rb'

zip -qr dist/saga.zip handler.rb Gemfile Gemfile.lock .bundle/config vendor/bundle
[ "$(unzip -l dist/saga.zip | grep -c 'vendor/bundle/ruby/3.3.0/')" -gt 0 ] || { echo "zip sin gemas 3.3.0"; exit 1; }
echo "OK: dist/saga.zip"