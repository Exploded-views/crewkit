"""Tests for the node stack checks in tools/lint-skills.py (check_node_stack).

The two files under docker/: node-stack.env (the two images, each NAME@sha256:<64 hex> or
UNPINNED) and node-stack.compose.yml (the compose template). Each test builds a temp tree, points
lint.ROOT at it, and reads the errors check_node_stack() adds."""
import importlib.util
import pathlib
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent.parent / "tools" / "lint-skills.py"
ENV = "docker/node-stack.env"
COMPOSE = "docker/node-stack.compose.yml"
HA = "a" * 64
HB = "b" * 64
TD = f"example/tailnet-image@sha256:{HA}"
CD = f"example/crew-image@sha256:{HB}"

GOOD_COMPOSE_HEAD = """\
services:
  tailnet:
    image: ${NODE_STACK_TAILNET_IMAGE}
    environment:
      - TS_USERSPACE=true
    volumes:
      - tailnet-state:/var/lib/tailscale
  crew:
    image: ${NODE_STACK_CREW_IMAGE}
    network_mode: "service:tailnet"
"""
GOOD_COMPOSE_TAIL = """\
    volumes:
      - crew-home:/home/crew
volumes:
  tailnet-state:
  crew-home:
"""


def load_lint():
    spec = importlib.util.spec_from_file_location("lint_skills", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def env_text(tailnet=TD, crew=CD):
    return f"NODE_STACK_TAILNET_IMAGE={tailnet}\nNODE_STACK_CREW_IMAGE={crew}\n"


def compose_text(extra=()):
    """The good template, with each line of extra added (indented) to the crew service."""
    return GOOD_COMPOSE_HEAD + "".join(f"    {line}\n" for line in extra) + GOOD_COMPOSE_TAIL


class NodeStack(unittest.TestCase):
    def check(self, env=None, compose=None):
        """Lint a temp tree holding docker/node-stack.env and docker/node-stack.compose.yml."""
        lint = load_lint()
        tree = tempfile.TemporaryDirectory()
        self.addCleanup(tree.cleanup)
        root = pathlib.Path(tree.name)
        (root / "docker").mkdir()
        (root / ENV).write_bytes((env_text() if env is None else env).encode())
        (root / COMPOSE).write_bytes((compose_text() if compose is None else compose).encode())
        lint.ROOT = root
        lint.errors.clear()
        lint.check_node_stack()
        return lint.errors

    def env_refused(self, text, what=""):
        errs = self.check(env=text)
        self.assertTrue(errs, f"not refused: {text!r}")
        self.assertTrue(all(ENV in e for e in errs), errs)
        if what:
            self.assertTrue(any(what in e for e in errs), errs)
        return errs

    def compose_refused(self, text, what):
        errs = self.check(compose=text)
        self.assertTrue(errs, f"not refused: {what}")
        self.assertTrue(all(COMPOSE in e for e in errs), errs)
        self.assertTrue(any(what in e for e in errs), errs)
        return errs

    # --- the pairs that pass ---

    def test_a_good_pair_passes(self):
        self.assertEqual(self.check(), [])

    def test_unpinned_passes_in_any_combination(self):
        for t, c in (("UNPINNED", "UNPINNED"), ("UNPINNED", CD), (TD, "UNPINNED")):
            self.assertEqual(self.check(env=env_text(t, c)), [], (t, c))

    def test_comments_and_blank_lines_pass(self):
        text = f"# the images\n\nNODE_STACK_CREW_IMAGE={CD}\n\n# and\nNODE_STACK_TAILNET_IMAGE={TD}\n"
        self.assertEqual(self.check(env=text), [])

    def test_a_registry_host_with_a_port_passes(self):
        self.assertEqual(self.check(env=env_text(f"example.test:5000/example/tailnet-image@sha256:{HA}")), [])

    # --- docker/node-stack.env ---

    def test_a_tag_instead_of_a_digest_fails(self):
        self.env_refused(env_text("example/tailnet-image:1.2.3"))
        self.env_refused(env_text(tailnet=TD, crew="example/crew-image:1.2.3"))

    def test_latest_fails(self):
        self.env_refused(env_text("example/tailnet-image:latest"))
        self.env_refused(env_text(tailnet=TD, crew="latest"))

    def test_a_tag_next_to_a_digest_fails(self):
        self.env_refused(env_text(f"example/tailnet-image:1.2.3@sha256:{HA}"))

    def test_a_bare_name_or_an_empty_value_fails(self):
        self.env_refused(env_text("example/tailnet-image"))
        self.env_refused(env_text(""))

    def test_a_lowercase_unpinned_fails(self):
        self.env_refused(env_text("unpinned"))
        self.env_refused(env_text("TODO"))

    def test_an_uppercase_hash_fails(self):
        self.env_refused(env_text(f"example/tailnet-image@sha256:{'A' * 64}"))

    def test_a_short_or_long_hash_fails(self):
        self.env_refused(env_text(f"example/tailnet-image@sha256:{'a' * 63}"))
        self.env_refused(env_text(f"example/tailnet-image@sha256:{'a' * 65}"))

    def test_a_hash_that_is_not_hex_or_not_sha256_fails(self):
        self.env_refused(env_text(f"example/tailnet-image@sha256:{'g' * 64}"))
        self.env_refused(env_text(f"example/tailnet-image@md5:{HA}"))

    def test_an_uppercase_name_fails(self):
        self.env_refused(env_text(f"Example/Tailnet-Image@sha256:{HA}"))

    def test_a_duplicate_key_fails(self):
        self.env_refused(env_text() + f"NODE_STACK_TAILNET_IMAGE={TD}\n", "duplicate")

    def test_an_unknown_key_fails(self):
        self.env_refused(env_text() + f"NODE_STACK_EXTRA_IMAGE={CD}\n", "NODE_STACK_EXTRA_IMAGE")

    def test_a_missing_key_fails(self):
        self.env_refused(f"NODE_STACK_TAILNET_IMAGE={TD}\n", "NODE_STACK_CREW_IMAGE")
        self.env_refused(f"NODE_STACK_CREW_IMAGE={CD}\n", "NODE_STACK_TAILNET_IMAGE")

    def test_a_line_that_is_not_a_pin_fails(self):
        self.env_refused(env_text() + "this is not a pin\n")

    def test_crlf_fails(self):
        self.env_refused(env_text().replace("\n", "\r\n"), "CR")

    def test_a_value_with_trailing_space_fails(self):
        self.env_refused(f"NODE_STACK_TAILNET_IMAGE={TD} \nNODE_STACK_CREW_IMAGE={CD}\n")
        self.env_refused(f"NODE_STACK_TAILNET_IMAGE=UNPINNED \nNODE_STACK_CREW_IMAGE={CD}\n")

    # --- docker/node-stack.compose.yml ---

    def test_privileged_fails(self):
        self.compose_refused(compose_text(["privileged: true"]), "privileged")

    def test_network_mode_host_fails(self):
        self.compose_refused(compose_text(["network_mode: host"]), "network_mode")
        self.compose_refused(compose_text(['network_mode: "host"']), "network_mode")

    def test_devices_fails(self):
        self.compose_refused(compose_text(["devices:", "  - /dev/net/tun:/dev/net/tun"]), "devices")

    def test_cap_add_fails(self):
        self.compose_refused(compose_text(["cap_add:", "  - NET_ADMIN"]), "cap_add")

    def test_pid_host_and_ipc_host_fail(self):
        self.compose_refused(compose_text(["pid: host"]), "pid")
        self.compose_refused(compose_text(["ipc: host"]), "ipc")

    def test_the_docker_socket_fails(self):
        self.compose_refused(compose_text(["volumes:", "  - /var/run/docker.sock:/var/run/docker.sock"]), "docker.sock")
        self.compose_refused(compose_text(["volumes:", "  - /run/docker.sock:/sock"]), "docker.sock")

    def test_a_host_path_mount_fails(self):
        for src in ("/srv/data", "./data", "../data", "~/data"):
            self.compose_refused(compose_text(["volumes:", f"  - {src}:/data"]), src)

    def test_latest_in_the_template_fails(self):
        self.compose_refused(compose_text(["command: echo example/crew-image:latest"]), ":latest")

    def test_a_literal_image_fails(self):
        for image in ("example/crew-image", f"example/crew-image@sha256:{HA}", "example/crew-image:1.2.3"):
            self.compose_refused(compose_text([f"image: {image}"]), "example/crew-image")

    def test_a_literal_image_in_another_service_fails(self):
        text = compose_text() + f"  extra:\n    image: example/crew-image@sha256:{HA}\n"
        self.compose_refused(text, "example/crew-image")

    def test_env_file_fails(self):
        self.compose_refused(compose_text(["env_file: ./secrets.env"]), "env_file")

    def test_ports_fails(self):
        self.compose_refused(compose_text(["ports:", '  - "8080:80"']), "ports")

    def test_a_missing_userspace_flag_fails(self):
        text = compose_text().replace("      - TS_USERSPACE=true\n", "      - TS_HOSTNAME=node\n")
        self.compose_refused(text, "TS_USERSPACE")

    def test_a_crew_service_outside_the_tailnet_namespace_fails(self):
        text = compose_text().replace('    network_mode: "service:tailnet"\n', "")
        self.compose_refused(text, "network_mode")

    def test_a_template_with_no_top_level_volumes_block_fails(self):
        text = compose_text().replace("volumes:\n  tailnet-state:\n  crew-home:\n", "")
        self.compose_refused(text, "volumes")

    def test_both_files_are_checked_in_one_run(self):
        errs = self.check(env=env_text("example/tailnet-image:1.2.3"), compose=compose_text(["privileged: true"]))
        self.assertTrue(any(ENV in e for e in errs), errs)
        self.assertTrue(any(COMPOSE in e for e in errs), errs)

    # --- gaps closed after the first mutation run ---

    def check_present(self, env=None, compose=None):
        """Lint a temp tree holding only the files given (None: that file is absent)."""
        lint = load_lint()
        tree = tempfile.TemporaryDirectory()
        self.addCleanup(tree.cleanup)
        root = pathlib.Path(tree.name)
        if env is not None or compose is not None:
            (root / "docker").mkdir()
        if env is not None:
            (root / ENV).write_bytes(env.encode())
        if compose is not None:
            (root / COMPOSE).write_bytes(compose.encode())
        lint.ROOT = root
        lint.errors.clear()
        lint.check_node_stack()
        return lint.errors

    def test_a_cr_in_a_comment_line_fails_and_says_so(self):
        # "CR line" and not "CR": the key NODE_STACK_CREW_IMAGE holds "CR" and must not satisfy this.
        self.env_refused("# the images\r\n" + env_text(), "CR line")
        self.env_refused(f"# the images\nNODE_STACK_TAILNET_IMAGE={TD}\r\nNODE_STACK_CREW_IMAGE={CD}\n", "CR line")

    def test_the_docker_socket_outside_a_mount_line_fails(self):
        self.compose_refused(
            compose_text(["environment:", "  - DOCKER_HOST=unix:///var/run/docker.sock"]), "docker.sock")
        self.compose_refused(compose_text(["command: ls /run/docker.sock"]), "docker.sock")

    def test_a_long_form_volume_with_a_host_path_source_fails(self):
        for src in ("/srv/data", "./data", "../data", "~/data"):
            self.compose_refused(
                compose_text(["volumes:", "  - type: volume", f"    source: {src}", "    target: /data"]), "source")

    def test_a_long_form_volume_of_type_bind_fails(self):
        self.compose_refused(compose_text(["volumes:", "  - type: bind", "    target: /data"]), "bind mount")
        self.compose_refused(compose_text(["volumes:", '  - type: "bind"', "    target: /data"]), "bind mount")

    def test_a_leftover_variable_fails_naming_it(self):
        self.compose_refused(compose_text(["environment: ${NODE_STACK_OTHER}"]), "NODE_STACK_OTHER")
        self.compose_refused(compose_text(["command: ${SOMETHING:-x}"]), "SOMETHING")
        self.compose_refused(compose_text(["command: echo $HOME"]), "HOME")

    def test_a_missing_tailnet_service_fails(self):
        block = ("  tailnet:\n    image: ${NODE_STACK_TAILNET_IMAGE}\n    environment:\n"
                 "      - TS_USERSPACE=true\n    volumes:\n      - tailnet-state:/var/lib/tailscale\n")
        self.assertIn(block, compose_text())
        self.compose_refused(compose_text().replace(block, ""), "no tailnet service")

    def test_a_missing_crew_service_fails(self):
        block = ('  crew:\n    image: ${NODE_STACK_CREW_IMAGE}\n    network_mode: "service:tailnet"\n'
                 "    volumes:\n      - crew-home:/home/crew\n")
        self.assertIn(block, compose_text())
        self.compose_refused(compose_text().replace(block, ""), "no crew service")

    def test_a_service_without_its_image_variable_fails(self):
        tailnet, crew = "    image: ${NODE_STACK_TAILNET_IMAGE}\n", "    image: ${NODE_STACK_CREW_IMAGE}\n"
        self.compose_refused(compose_text().replace(tailnet, ""), "the tailnet service must have image")
        self.compose_refused(compose_text().replace(crew, ""), "the crew service must have image")
        # the other service's variable is a good variable on its own line, but not this service's image
        self.compose_refused(compose_text().replace(crew, tailnet), "the crew service must have image")

    def test_userspace_networking_set_to_anything_but_true_fails(self):
        flag = "      - TS_USERSPACE=true\n"
        self.assertIn(flag, compose_text())
        self.compose_refused(compose_text().replace(flag, "      - TS_USERSPACE=false\n"), "TS_USERSPACE")
        self.compose_refused(compose_text().replace(flag, "      - TS_USERSPACE=\n"), "TS_USERSPACE")
        self.compose_refused(
            compose_text().replace("    environment:\n" + flag, "    environment:\n      TS_USERSPACE: false\n"),
            "TS_USERSPACE")

    def test_a_crew_service_in_another_network_mode_fails(self):
        mode = '    network_mode: "service:tailnet"\n'
        self.assertIn(mode, compose_text())
        self.compose_refused(compose_text().replace(mode, '    network_mode: "service:other"\n'), "network_mode")
        self.compose_refused(compose_text().replace(mode, "    network_mode: bridge\n"), "network_mode")

    def test_only_the_pins_file_present_is_an_error_naming_the_template(self):
        errs = self.check_present(env=env_text())
        self.assertEqual(len(errs), 1, errs)
        self.assertIn(COMPOSE, errs[0])
        self.assertIn("missing", errs[0])

    def test_only_the_template_present_is_an_error_naming_the_pins_file(self):
        errs = self.check_present(compose=compose_text())
        self.assertEqual(len(errs), 1, errs)
        self.assertIn(ENV, errs[0])
        self.assertIn("missing", errs[0])

    def test_neither_file_present_passes_silently(self):
        self.assertEqual(self.check_present(), [])

    def test_an_image_value_with_trailing_whitespace_passes(self):
        text = compose_text().replace("${NODE_STACK_TAILNET_IMAGE}\n", "${NODE_STACK_TAILNET_IMAGE}  \n")
        text = text.replace("${NODE_STACK_CREW_IMAGE}\n", "${NODE_STACK_CREW_IMAGE}\t\n")
        self.assertIn("${NODE_STACK_TAILNET_IMAGE}  \n", text)
        self.assertIn("${NODE_STACK_CREW_IMAGE}\t\n", text)
        self.assertEqual(self.check(compose=text), [])

    # --- the template is an allowlist ---
    #
    # One shape per line, as in libexec/ck/nodestack.sh: comments and blank lines; `services:` and
    # `volumes:` at the top; a service `  NAME:`; under it image (one of the two variables),
    # network_mode "service:NAME", environment (TS_USERSPACE=true only) and volumes (NAME:/ABS/PATH,
    # NAME declared at the top level); under the top-level volumes a bare `  NAME:`. Anything else fails.

    def refused_any(self, text, label=""):
        errs = self.check(compose=text)
        self.assertTrue(errs, f"not refused: {label or text!r}")
        self.assertTrue(all(COMPOSE in e for e in errs), errs)
        return errs

    def sub(self, old, new, text=None):
        base = compose_text() if text is None else text
        self.assertIn(old, base)
        return base.replace(old, new, 1)

    def test_a_bare_dot_or_two_dots_as_a_bind_source_fails(self):
        for new in ("- .:/home/crew", "- ..:/home/crew",
                    "- type: volume\n        source: .\n        target: /x",
                    "- type: volume\n        source: ..\n        target: /x"):
            self.refused_any(self.sub("- crew-home:/home/crew", new), new)

    def test_a_host_bind_through_a_named_volumes_driver_options_fails(self):
        for tail in ("    driver_opts:\n      type: none\n      o: bind\n      device: /\n",
                     "    driver: local\n", "    external: true\n"):
            self.refused_any(compose_text() + tail, tail)

    def test_flow_style_escaped_keys_block_scalars_and_tags_fail(self):
        for extra in (("extra: {image: busybox}",), ('volumes: ["/:/host"]',), ('"privil\\x65ged": true',),
                      ('network_mode: "hos\\x74"',), ('"im\\x61ge": busybox',), ("pid: >-", "host"),
                      ("network_mode: !!str host",), ("pid: &p host",), ("command: |", "ls")):
            self.refused_any(compose_text(extra), extra)

    def test_the_keys_the_contract_forbids_and_their_neighbours_fail(self):
        for key in ("group_add:", "dns: 8.8.8.8", "dns_search: example.test", "extra_hosts:", "sysctls:",
                    "user: root", "security_opt:", "userns_mode: host", "uts: host", "cgroup: host",
                    "cgroup_parent: x", "volumes_from:", "build: .", "extends:", "privileged: false",
                    "cap_drop:", "command: ls", "entrypoint: sh", "restart: always", "labels:",
                    "networks:", "expose:", "healthcheck:", "tmpfs: /tmp", "init: true", "devices:",
                    "ports:", "env_file: x"):
            self.refused_any(compose_text((key,)), key)

    def test_a_repeated_image_or_network_mode_key_in_one_service_fails(self):
        self.refused_any(compose_text(("image: ${NODE_STACK_CREW_IMAGE}",)))
        self.refused_any(compose_text(('network_mode: "service:tailnet"',)))

    def test_a_network_mode_other_than_service_name_fails(self):
        for mode in ("bridge", '"container:abc"', "none"):
            self.refused_any(self.sub('network_mode: "service:tailnet"', f"network_mode: {mode}"), mode)

    def test_an_environment_entry_other_than_userspace_true_fails(self):
        for entry in ("TS_USERSPACE=false", "TS_ROUTES=example-routes", "TS_EXTRA_ARGS=--accept-routes",
                      "TS_EXTRA_ARGS=--advertise-exit-node", "TS_ACCEPT_DNS=true", "TS_AUTHKEY=x", "FOO=bar",
                      "TS_USERSPACE"):
            self.refused_any(self.sub("- TS_USERSPACE=true", f"- TS_USERSPACE=true\n      - {entry}"), entry)

    def test_a_volume_item_must_be_a_declared_name_and_an_absolute_path(self):
        for item in ("ghost:/home/crew", "crew-home:home/crew", "crew-home:/home/../etc",
                     "crew-home:/home/crew:ro", "crew-home:/", "crew-home", "crew-home:", "/crew-home:/x",
                     "crew-home:/home/cr ew", "$HOME:/x", "Crew-Home:/x"):
            self.refused_any(self.sub("- crew-home:/home/crew", f"- {item}"), item)

    def test_a_top_level_key_other_than_services_and_volumes_fails(self):
        for tail in ("networks:\n  default:\n", "include:\n  - other.yml\n", "x-extra: 1\n",
                     "configs:\n  c:\n"):
            self.refused_any(compose_text() + tail, tail)

    def test_a_tab_an_odd_indent_trailing_blanks_and_a_stray_line_fail(self):
        self.refused_any(self.sub("\n  crew:\n", "\n\tcrew:\n"), "tab")
        self.refused_any(self.sub("    network_mode:", "   network_mode:"), "odd indent")
        self.refused_any(self.sub('network_mode: "service:tailnet"', 'network_mode: "service:tailnet"   '), "trailing")
        self.refused_any(compose_text() + "stray words\n", "stray")
        self.refused_any(compose_text() + "  - dangling\n", "dangling")

    def test_a_carriage_return_a_control_byte_or_a_non_ascii_byte_fails(self):
        for tail in ("# note\r\n", "# note \x01\n", "# caf\u00e9\n", "# a\x00b\n"):
            self.refused_any(compose_text() + tail, repr(tail))

    def test_a_service_with_no_image_or_an_image_outside_a_service_fails(self):
        self.refused_any(self.sub("    image: ${NODE_STACK_CREW_IMAGE}\n", ""), "no image")
        self.refused_any(compose_text() + "image: ${NODE_STACK_CREW_IMAGE}\n", "image at the top")

    def test_comments_stay_free_text_and_the_good_template_still_passes(self):
        text = "# a note: keys like group_add or dns are refused below\n" + compose_text()
        self.assertEqual(self.check(compose=text), [])

    def test_a_pins_name_must_start_with_a_lowercase_letter_or_digit(self):
        for name in ("--x", ".x", "/x", "-x"):
            self.env_refused(env_text(f"{name}@sha256:{HA}"))

    # Each of these asks for the grammar's own refusal, since the crew and tailnet requirements
    # also fail a template that damages those two services.

    def refused_as(self, text, what):
        errs = self.refused_any(text, what)
        self.assertTrue(any(what in e for e in errs), errs)

    def test_a_service_with_no_image_fails_in_the_middle_and_at_the_end(self):
        self.refused_as(self.sub("    image: ${NODE_STACK_TAILNET_IMAGE}\n", ""), "the tailnet service must have image")
        services, volumes = compose_text().split("\nvolumes:\n  tailnet-state:\n")
        last = "volumes:\n  tailnet-state:\n" + volumes + services + "\n"
        self.refused_as(self.sub("    image: ${NODE_STACK_CREW_IMAGE}\n", "", last), "the crew service must have image")

    def test_a_top_level_block_given_twice_fails(self):
        self.refused_as(compose_text() + "volumes:\n  other:\n", "a second top-level block")

    def test_a_volume_path_with_an_empty_segment_or_a_trailing_slash_fails(self):
        for item in ("crew-home://srv/data", "crew-home:/srv//data", "crew-home:/srv/data/"):
            self.refused_as(self.sub("- crew-home:/home/crew", f"- {item}"), "an empty segment")

    def test_a_nul_byte_is_named_as_one(self):
        self.refused_as(compose_text() + "# a\x00b\n", "a NUL byte")

    def test_a_nul_byte_in_the_pins_file_fails_in_a_comment_too(self):
        self.env_refused("# a\x00b\n" + env_text(), "a NUL byte")
        self.env_refused(env_text("UNPIN\x00NED"), "a NUL byte")

    def test_a_service_name_or_a_volume_name_given_twice_fails(self):
        extra = "  crew:\n    image: ${NODE_STACK_CREW_IMAGE}\n    network_mode: \"service:tailnet\"\n"
        self.refused_as(self.sub("\nvolumes:\n  tailnet-state:\n", "\n" + extra + "volumes:\n  tailnet-state:\n"),
                        "a name given twice")
        self.refused_as(compose_text() + "  crew-home:\n", "a name given twice")

    def test_a_service_and_a_volume_may_share_a_name(self):
        self.assertEqual(self.check(compose=compose_text() + "  crew:\n"), [])

    def test_a_tailnet_service_with_no_environment_block_fails_for_the_userspace_flag(self):
        # a grammatical template: only the userspace requirement can refuse it
        text = self.sub("    environment:\n      - TS_USERSPACE=true\n", "")
        self.compose_refused(text, "TS_USERSPACE")

    # --- the stack's own shape, the same rules as libexec/ck/nodestack.sh ---

    def only(self, text, what):
        """Refused for exactly this reason, and nothing else."""
        errs = self.refused_any(text, what)
        self.assertEqual(len(errs), 1, errs)
        self.assertIn(what, errs[0])

    def test_a_third_service_fails(self):
        extra = "  extra:\n    image: ${NODE_STACK_CREW_IMAGE}\n"
        self.only(self.sub("\nvolumes:\n  tailnet-state:\n", "\n" + extra + "volumes:\n  tailnet-state:\n"),
                  "a service other than tailnet and crew")

    def test_network_mode_on_the_tailnet_service_fails(self):
        for target in ("crew", "tailnet"):
            self.only(self.sub("    environment:\n", f'    network_mode: "service:{target}"\n    environment:\n'),
                      "a service line outside the allowed shapes")

    def test_the_crew_service_cannot_mount_the_tailnet_state(self):
        text = self.sub("- crew-home:/home/crew", "- tailnet-state:/home/crew")
        self.only(text, "tailnet-state is the tailnet service's volume only")
        self.only(self.sub("    volumes:\n      - tailnet-state:/var/lib/tailscale\n", "", text),
                  "tailnet-state is the tailnet service's volume only")

    def test_the_tailnet_service_mounts_only_tailnet_state(self):
        self.only(self.sub("- tailnet-state:/var/lib/tailscale", "- crew-home:/var/lib/tailscale"),
                  "the tailnet service mounts only tailnet-state")

    def test_each_requirement_is_reported_once(self):
        self.only(self.sub("    environment:\n      - TS_USERSPACE=true\n", ""), "the tailnet service must set")
        self.only(self.sub('    network_mode: "service:tailnet"\n', ""), "the crew service must have network_mode")
        self.only(self.sub("    image: ${NODE_STACK_CREW_IMAGE}\n", "    image: ${NODE_STACK_TAILNET_IMAGE}\n"),
                  "the crew service must have image")

    def test_no_volumes_block_and_no_mounts_is_reported_as_that_alone(self):
        # nothing mounts a volume, so only the missing block can refuse it
        text = compose_text().replace("    volumes:\n      - tailnet-state:/var/lib/tailscale\n", "")
        text = text.replace("    volumes:\n      - crew-home:/home/crew\n", "")
        text = text.replace("volumes:\n  tailnet-state:\n  crew-home:\n", "")
        self.only(text, "no top-level volumes: block")

    def test_the_userspace_flag_under_the_crew_service_does_not_count_for_the_tailnet_service(self):
        text = self.sub("    environment:\n      - TS_USERSPACE=true\n", "")
        text = self.sub('    network_mode: "service:tailnet"\n',
                        '    network_mode: "service:tailnet"\n    environment:\n      - TS_USERSPACE=true\n', text)
        self.only(text, "the tailnet service must set TS_USERSPACE=true")

    def test_a_missing_thing_is_reported_with_no_line_number(self):
        errs = self.refused_any(self.sub("    environment:\n      - TS_USERSPACE=true\n", ""))
        self.assertNotIn("line", errs[0])

    def test_a_nul_byte_on_a_later_line_is_reported_on_that_line(self):
        self.env_refused("# one\n# two\n" + env_text("UNPIN\x00NED"), "line 3: a NUL byte")
        n = compose_text().count("\n") + 1
        self.only(compose_text() + "# a\x00b\n", f"line {n}: refused: a NUL byte")

    # --- the real tree ---

    def test_the_real_tree_lints_clean(self):
        lint = load_lint()
        lint.errors.clear()
        lint.check_node_stack()
        self.assertEqual(lint.errors, [])

    def test_main_runs_the_check(self):
        # check_node_stack is called from main() with the other pin checks, not left dead.
        src = SCRIPT.read_text(encoding="utf-8")
        main = src[src.index("def main():"):]
        self.assertIn("check_node_stack()", main)
        self.assertLess(main.index("check_pins()"), main.index("check_node_stack()"))


if __name__ == "__main__":
    unittest.main()
