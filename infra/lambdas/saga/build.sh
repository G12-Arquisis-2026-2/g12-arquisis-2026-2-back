#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

bundle config set --local path vendor/bundle
bundle config set --local deployment true
bundle install
bundle exec ruby -c handler.rb

mkdir -p dist
rm -f dist/saga.zip
zip -qr dist/saga.zip handler.rb Gemfile Gemfile.lock .bundle/config vendor/bundle
