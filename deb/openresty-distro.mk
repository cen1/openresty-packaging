# openresty-distro: the OpenResty core server built against the distribution's
# OpenSSL, PCRE2 and zlib instead of openresty-openssl3, openresty-pcre2 and
# openresty-zlib. It needs no other package from this repository, but replaces
# the openresty package. Not part of "make build"; CI builds it on trixie.

.PHONY: openresty-distro-download
openresty-distro-download:
	rm -f *.orig.tar.*
	wget -nH --cut-dirs=100 --mirror 'https://openresty.org/download/openresty-$(OR_VER).tar.gz'
	cp openresty-$(OR_VER).tar.gz openresty-distro_$(OR_VER).orig.tar.gz

.PHONY: openresty-distro-build
openresty-distro-build: | openresty-distro-clean openresty-distro-download
	sudo apt-get -y -qq install libssl-dev libpcre2-dev zlib1g-dev systemtap-sdt-dev $(deb_toolchain_pkgs)
	rm -f *.deb *.debian.tar.xz *.dsc *.changes
	tar xf openresty-distro_$(OR_VER).orig.tar.gz --strip-components=1 -C openresty-distro
	cd openresty-distro \
		&& tpage --define distro=$(DISTRO) debian/changelog.tt2 > debian/changelog \
		&& $(DEBUILD) --no-lintian $(OPTS) -j$(JOBS)
	#if [ -f ./upload ]; then ./upload || exit 1; fi

.PHONY: openresty-distro-clean
openresty-distro-clean:
	cd openresty-distro && debclean || true
	find openresty-distro -maxdepth 1 ! -name 'debian' ! -name 'openresty-distro' -print | xargs rm -rf
	rm -f openresty-distro*.deb
	rm -f openresty-distro_*.*
