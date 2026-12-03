require "minitest/autorun"
require "open3"
require "tmpdir"
require "yaml"

class SakeWorkTraceTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  REDIS = "sake-work-trace-redis"
  PROFILE = "FLUOSE_DEPLOYMENT_PROFILE"
  URL = "FLUOSE_WORK_TRACE_REDIS_URL"
  RELEASES = %w[deps api worker studio].freeze

  def documents(*command)
    output, error, status = Open3.capture3(*command, chdir: ROOT)
    assert status.success?, error
    YAML.load_stream(output).compact
  end

  def render_overlay
    manifests = documents("kubectl", "kustomize", "apps/colima/sake")
    Dir.mktmpdir do |dir|
      RELEASES.to_h do |name|
        release = resource(manifests, "HelmRelease", "sake-#{name}")
        spec = release.fetch("spec")
        values = spec.fetch("valuesFrom").first
        config = resource(manifests, "ConfigMap", values.fetch("name"))
        assert_equal "sake", config.dig("metadata", "namespace")
        path = File.join(dir, "#{name}.yaml")
        File.write(path, config.fetch("data").fetch(values.fetch("valuesKey")))
        [name, documents("helm", "template", spec.fetch("releaseName"),
          spec.dig("chart", "spec", "chart"), "-n", spec.fetch("targetNamespace"), "-f", path)]
      end
    end
  end

  def resource(manifests, kind, name)
    manifests.find { |manifest| manifest["kind"] == kind && manifest.dig("metadata", "name") == name }
  end

  def pod_labels(deploy)
    deploy.dig("spec", "template", "metadata", "labels")
  end

  def test_redis_and_studio_policies_match_rendered_workloads
    rendered = render_overlay
    deps = rendered.fetch("deps")
    deploy = resource(deps, "Deployment", REDIS)
    service = resource(deps, "Service", REDIS)
    policy = resource(deps, "NetworkPolicy", REDIS)
    [deploy, service, policy].each { |doc| assert_equal "sake", doc.dig("metadata", "namespace") }
    assert_equal 1, deploy.dig("spec", "replicas")
    assert_equal "Recreate", deploy.dig("spec", "strategy", "type")
    assert_equal "ClusterIP", service.dig("spec", "type")
    assert_equal pod_labels(deploy), service.dig("spec", "selector")
    assert_equal pod_labels(deploy), policy.dig("spec", "podSelector", "matchLabels")
    assert_equal %w[Ingress Egress], policy.dig("spec", "policyTypes")
    assert_empty policy.dig("spec", "egress")
    consumers = %w[worker studio].map do |name|
      {"podSelector" => {"matchLabels" => pod_labels(resource(rendered.fetch(name), "Deployment", "sake-#{name}"))}}
    end
    assert_equal [{"from" => consumers, "ports" => [{"protocol" => "TCP", "port" => 6379}]}], policy.dig("spec", "ingress")

    pod = deploy.dig("spec", "template", "spec")
    container = pod.fetch("containers").first
    assert_equal false, pod.fetch("automountServiceAccountToken")
    assert_equal true, pod.dig("securityContext", "runAsNonRoot")
    assert_equal true, container.dig("securityContext", "readOnlyRootFilesystem")
    assert_match(/\Aredis:7\.4\.12-alpine@sha256:[0-9a-f]{64}\z/, container.fetch("image"))
    assert_equal [{"name" => "auth", "mountPath" => "/run/work-trace-auth", "readOnly" => true}], container.fetch("volumeMounts")
    assert_equal [{"name" => "auth", "secret" => {"secretName" => "sake-work-trace-redis-auth",
      "defaultMode" => 0o440, "items" => [{"key" => "password-sha256", "path" => "password-sha256"}]}}], pod.fetch("volumes")
    settings = container.fetch("args").first.lines.map(&:strip)
    assert_empty [%q(save ""), "appendonly no", "databases 1", "protected-mode yes", "maxmemory 128mb",
      "maxmemory-policy noeviction", "user default reset off",
      'user work-trace reset on #$hash ~fluose:work-trace-body:v1:* +config|get +info +mget +set +client|setinfo'] - settings
    assert_nil resource(deps, "PersistentVolumeClaim", REDIS)
    assert_nil resource(deps, "Ingress", REDIS)
    assert_equal ["--appendonly", "yes", "--appendfsync", "everysec"],
      resource(deps, "Deployment", "sake-redis").dig("spec", "template", "spec", "containers", 0, "args")

    studio = rendered.fetch("studio")
    studio_policy = resource(deps, "NetworkPolicy", "sake-studio-ingress-only")
    assert_equal pod_labels(resource(studio, "Deployment", "sake-studio")), studio_policy.dig("spec", "podSelector", "matchLabels")
    assert_equal ["Ingress"], studio_policy.dig("spec", "policyTypes")
    assert_equal [{"from" => [{"namespaceSelector" => {"matchLabels" => {"kubernetes.io/metadata.name" => "ingress-nginx"}},
      "podSelector" => {"matchLabels" => {"app.kubernetes.io/name" => "ingress-nginx",
        "app.kubernetes.io/instance" => "ingress-nginx", "app.kubernetes.io/component" => "controller"}}}],
      "ports" => [{"protocol" => "TCP", "port" => 4111}]}], studio_policy.dig("spec", "ingress")
    assert_equal "basic", resource(studio, "Ingress", "sake-studio").dig("metadata", "annotations", "nginx.ingress.kubernetes.io/auth-type")
  end

  def test_only_colima_worker_and_studio_get_the_contract
    rendered = render_overlay
    deps = rendered.fetch("deps")
    assert_match(%r{@sake-postgres:5432/}, resource(deps, "Secret", "sake-dev-secrets").dig("stringData", "DATABASE_URL"))
    assert_nil resource(deps, "Secret", "sake-work-trace-redis-auth")
    assert_nil resource(deps, "Secret", "sake-work-trace-redis-client")
    refute_includes YAML.dump(rendered.fetch("api")), "FLUOSE_"

    %w[worker studio].each do |name|
      manifests = rendered.fetch(name)
      deploy = resource(manifests, "Deployment", "sake-#{name}")
      container = deploy.dig("spec", "template", "spec", "containers", 0)
      config_map = container.fetch("envFrom").first.dig("configMapRef", "name")
      data = resource(manifests, "ConfigMap", config_map).fetch("data")
      assert_equal "colima-sake-development", data.fetch(PROFILE)
      assert_equal "sake-minio", data.fetch("OBJECT_STORE_ENDPOINT")
      assert_equal "sake-dev", data.fetch("OBJECT_STORE_BUCKET")
      assert_nil data[URL]
      assert_includes container.fetch("envFrom"), {"secretRef" => {"name" => "sake-dev-secrets", "optional" => false}}
      assert_equal [{"name" => URL, "valueFrom" => {"secretKeyRef" => {
        "name" => "sake-work-trace-redis-client", "key" => URL, "optional" => true}}}],
        container.fetch("env").select { |env| env.fetch("name") == URL }
      assert_equal "redis://sake-redis:6379", data.fetch("REDIS_URL") if name == "worker"
      defaults = documents("helm", "template", "sake-#{name}", "charts/sake-#{name}", "-n", "test", "--set", "image.tag=test")
      refute_includes YAML.dump(defaults), "FLUOSE_"
    end

    defaults = documents("helm", "template", "sake-deps", "charts/sake-deps", "-n", "test")
    refute_includes YAML.dump(defaults), REDIS
    assert_nil resource(defaults, "NetworkPolicy", "sake-studio-ingress-only")
  end
end
