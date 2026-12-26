selection_catalog = custom_target(
    'games-selection-summary-catalog',
    input: 'games-selection-summary.po',
    output: meson.project_name() + '.mo',
    command: [find_program('msgfmt'), '--check-format', '-o', '@OUTPUT@', '@INPUT@'],
    build_by_default: true,
)
