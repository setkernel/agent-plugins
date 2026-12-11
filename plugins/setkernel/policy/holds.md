# Version holds (setkernel org policy)

Source: https://github.com/setkernel/agent-plugins/blob/main/policy/versions.json. Never raise a held dependency past its hold anywhere: package.json and lockfiles, `.nvmrc`, `engines`, `actions/setup-node`, Docker images, the runner image. A hold changes only when Raghav updates the source; to propose lifting one, open an issue in setkernel/hq.

- **phpcs-3**: PHP_CodeSniffer stays on 3.x. squizlabs/php_codesniffer 3.x wherever WordPress Coding Standards (WPCS) is used. Why: WPCS 3.4.1 (2026-07-27) requires squizlabs/php_codesniffer ^3.13.5; PHPCS 4.0.4 is out. Lifts when: A WPCS release supports PHPCS 4 and Raghav has tested it.
