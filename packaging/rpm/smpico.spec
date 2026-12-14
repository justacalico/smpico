%global debug_package %{nil}
%global __strip /bin/true

Name:           smpico
Version:        %{pkg_version}
Release:        %{pkg_release}%{?dist}
Summary:        PICO VR headset companion
License:        AGPL-3.0-only AND Apache-2.0
URL:            https://gitlab.com/HttpAnimations/smpico
Source0:        %{name}-%{version}.tar.gz

Requires:       gtk3
Requires:       java-headless
Recommends:     android-tools

%description
Desktop app for PICO VR headsets. Installs games and apps over adb, manages
packages and files, streams the headset display and downloads PicoLand games.

%prep
%setup -q

%build

%install
rm -rf %{buildroot}
mkdir -p %{buildroot}/opt/smpico %{buildroot}%{_bindir}
cp -a bundle/. %{buildroot}/opt/smpico/
ln -s /opt/smpico/smpico %{buildroot}%{_bindir}/smpico
install -Dm644 smpico.desktop %{buildroot}%{_datadir}/applications/smpico.desktop
install -Dm644 smpico.png %{buildroot}%{_datadir}/icons/hicolor/512x512/apps/smpico.png
install -Dm644 LICENSE %{buildroot}%{_datadir}/licenses/smpico/LICENSE

%files
%{_bindir}/smpico
/opt/smpico/
%{_datadir}/applications/smpico.desktop
%{_datadir}/icons/hicolor/512x512/apps/smpico.png
%license %{_datadir}/licenses/smpico/LICENSE
