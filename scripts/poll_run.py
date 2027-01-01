#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Poll a GitHub Actions run and print the status of every job step.

Usage: python3 scripts/poll_run.py [run_id]
"""

import json
import os
import sys
import time
import urllib.request

REPO = '1472197896-boop/haijiao-ios'
TOKEN = os.environ.get('GITHUB_TOKEN', '')
API = 'https://api.github.com/repos/%s/actions' % REPO


def get(path):
    req = urllib.request.Request(API + path)
    req.add_header('Authorization', 'Bearer ' + TOKEN)
    req.add_header('Accept', 'application/vnd.github+json')
    req.add_header('User-Agent', 'minis')
    with urllib.request.urlopen(req, timeout=25) as r:
        return json.loads(r.read().decode('utf-8'))


def main():
    run_id = sys.argv[1] if len(sys.argv) > 1 else ''
    while True:
        runs = get('/runs?per_page=8')['workflow_runs']
        target = None
        if run_id:
            for x in runs:
                if str(x['id']) == str(run_id):
                    target = x
                    break
        else:
            for x in runs:
                if x['name'] == 'iOS Build (Intel)' and x['status'] != 'completed':
                    target = x
                    break
        if target is None:
            print('no active Intel run found')
            return 2
        print('run %s | %s | %s / %s | %s'
              % (target['id'], target['name'], target['status'],
                 target['conclusion'], target['head_sha'][:8]))
        if target['status'] == 'completed':
            jobs = get('/runs/%s/jobs?per_page=20' % target['id'])['jobs']
            for j in jobs:
                print('JOB %s -> %s' % (j['name'], j['conclusion']))
                for s in j.get('steps', []):
                    print('   %-32s %-12s %s'
                          % (s['name'], s['conclusion'],
                             s.get('number')))
            return 0 if target['conclusion'] == 'success' else 1
        try:
            jobs = get('/runs/%s/jobs?per_page=20' % target['id'])['jobs']
            for j in jobs:
                print('  JOB %s -> %s' % (j['name'], j['conclusion']))
                for s in j.get('steps', []):
                    print('     %-32s %-12s' % (s['name'], s['conclusion']))
        except Exception as e:
            print('  (jobs poll failed: %s)' % e)
        time.sleep(20)


if __name__ == '__main__':
    sys.exit(main())
