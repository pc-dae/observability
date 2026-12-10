# The host collector's configuration for the upstream otelcol-contrib RPM, built by build-rpm.sh, see ../../README.md.
# It doesn't touch the upstream package's files: the configuration is at its own path and a systemd drop-in, which an
# otelcol-contrib upgrade leaves alone, makes the service use it.
Name:           otelcol-host-config
Version:        %{pkg_version}
Release:        1
Summary:        OpenTelemetry Collector configuration for hosts
License:        Proprietary
BuildArch:      noarch
# The collector version the configuration is written and validated for, or a later one
Requires(pre):  otelcol-contrib >= %{collector_version}
Requires:       otelcol-contrib >= %{collector_version}
Requires:       systemd
Source0:        config.yaml
Source1:        10-otelcol-host.conf

%description
Configuration for the otelcol-contrib collector on hosts, sending host metrics and logs to the otel forwarder or the
targets. The settings only known on the host, e.g. the forwarder's domain, are environment variables, read from
/etc/otelcol-host/runtime.env, which the deployment writes.
Built for the %{environment} environment, for otelcol-contrib %{collector_version} or later.

%prep

%build

%install
install -D -m 0640 %{SOURCE0} %{buildroot}/etc/otelcol-host/config.yaml
install -D -m 0644 %{SOURCE1} %{buildroot}/etc/systemd/system/otelcol-contrib.service.d/10-otelcol-host.conf
install -d -m 0750 %{buildroot}/var/lib/otelcol-host

%files
%dir %attr(0750,root,otelcol-contrib) /etc/otelcol-host
# Replaced on upgrade, a locally changed file is saved as config.yaml.rpmsave
%config %attr(0640,root,otelcol-contrib) /etc/otelcol-host/config.yaml
%dir /etc/systemd/system/otelcol-contrib.service.d
/etc/systemd/system/otelcol-contrib.service.d/10-otelcol-host.conf
# The persistent sending queues
%dir %attr(0750,otelcol-contrib,otelcol-contrib) /var/lib/otelcol-host

%post
systemctl daemon-reload >/dev/null 2>&1 || :
# The upstream RPM neither enables nor starts the service
systemctl enable otelcol-contrib.service >/dev/null 2>&1 || :
systemctl restart otelcol-contrib.service >/dev/null 2>&1 || :

%postun
systemctl daemon-reload >/dev/null 2>&1 || :
if [ "$1" -eq 0 ]; then
    # Removed, the service goes back to the upstream configuration
    systemctl try-restart otelcol-contrib.service >/dev/null 2>&1 || :
fi
