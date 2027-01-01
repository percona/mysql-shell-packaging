#!/bin/sh

shell_quote_string() {
    echo "$1" | sed -e 's,\([^a-zA-Z0-9/_.=-]\),\\\1,g'
}

# Clones $1 (optionally into directory $2) retrying with backoff on failure.
# Transient GitHub auth/rate-limit hiccups (e.g. "could not read Username ...
# No such device or address" from many parallel unauthenticated clones)
# should not fail the whole build on the first bad attempt.
git_clone_with_retry() {
    repo_url="$1"
    dest_dir="$2"
    max_attempts=10
    attempt=1
    delay=15
    while [ $attempt -le $max_attempts ]; do
        echo "Cloning ${repo_url} (attempt ${attempt}/${max_attempts})..."
        if [ -n "$dest_dir" ]; then
            rm -rf "$dest_dir"
            GIT_TERMINAL_PROMPT=0 git clone "$repo_url" "$dest_dir"
        else
            GIT_TERMINAL_PROMPT=0 git clone "$repo_url"
        fi
        clone_retval=$?
        if [ $clone_retval = 0 ]; then
            return 0
        fi
        if [ $attempt -lt $max_attempts ]; then
            echo "Clone attempt ${attempt}/${max_attempts} failed (exit ${clone_retval}). Retrying in ${delay}s..."
            sleep $delay
        fi
        attempt=$((attempt + 1))
        delay=$((delay * 2))
    done
    echo "Failed to clone ${repo_url} after ${max_attempts} attempts"
    return $clone_retval
}

usage () {
    cat <<EOF
Usage: $0 [OPTIONS]
    The following options may be given :
        --builddir=DIR      Absolute path to the dir where all actions will be performed
        --get_sources       Source will be downloaded from github
        --build_src_rpm     If it is 1 src rpm will be built
        --build_source_deb  If it is 1 source deb package will be built
        --build_rpm         If it is 1 rpm will be built
        --build_deb         If it is 1 deb will be built
        --build_tarball     If it is 1 tarball will be built
        --install_deps      Install build dependencies(root previlages are required)
        --branch_db         Branch for build (Percona-Server or mysql-server)
        --repo              Repo for build (Percona-Server or mysql-server)
        --repo_protobuf     Protobuf repo for build and linkage
        --repo_mysqlshell   mysql-shell repo
        --mysqlshell_branch Branch for mysql-shell
        --protobuf_branch   Branch for protobuf
        --rpm_release       RPM version( default = 1)
        --deb_release       DEB version( default = 1)
        --help) usage ;;
Example $0 --builddir=/tmp/PS80 --get_sources=1 --build_src_rpm=1 --build_rpm=1
EOF
        exit 1
}

append_arg_to_args () {
    args="$args "$(shell_quote_string "$1")
}

parse_arguments() {
    pick_args=
    if test "$1" = PICK-ARGS-FROM-ARGV
    then
        pick_args=1
        shift
    fi
    for arg do
        val=$(echo "$arg" | sed -e 's;^--[^=]*=;;')
        case "$arg" in
            # these get passed explicitly to mysqld
            --builddir=*) WORKDIR="$val" ;;
            --build_src_rpm=*) SRPM="$val" ;;
            --build_source_deb=*) SDEB="$val" ;;
            --build_rpm=*) RPM="$val" ;;
            --build_deb=*) DEB="$val" ;;
            --get_sources=*) SOURCE="$val" ;;
            --build_tarball=*) TARBALL="$val" ;;
            --branch_db=*) BRANCH="$val" ;;
            --repo=*) REPO="$val" ;;
            --install_deps=*) INSTALL="$val" ;;
            --repo_protobuf=*) PROTOBUF_REPO="$val" ;;
            --repo_mysqlshell=*) SHELL_REPO="$val" ;;
            --mysqlshell_branch=*) SHELL_BRANCH="$val" ;;
            --protobuf_branch=*) PROTOBUF_BRANCH="$val" ;;
            --rpm_release=*) RPM_RELEASE="$val" ;;
            --deb_release=*) DEB_RELEASE="$val" ;;
            --help) usage ;;
            *)
                if test -n "$pick_args"
                then
                    append_arg_to_args "$arg"
                fi
            ;;
        esac
    done
}

check_workdir(){
    if [ "x$WORKDIR" = "x$CURDIR" ]
    then
        echo >&2 "Current directory cannot be used for building!"
        exit 1
    else
        if ! test -d "$WORKDIR"
        then
            echo >&2 "$WORKDIR is not a directory."
            exit 1
        fi
    fi
    return
}

add_percona_yum_repo(){
    if [ ! -f /etc/yum.repos.d/percona-dev.repo ]
    then
        curl -o /etc/yum.repos.d/percona-dev.repo https://jenkins.percona.com/yum-repo/percona-dev.repo
        sed -i 's:$basearch:x86_64:g' /etc/yum.repos.d/percona-dev.repo
    fi
    return
}

add_percona_apt_repo(){
    if [ ! -f /etc/apt/sources.list.d/percona-dev.list ]; then
        cat >/etc/apt/sources.list.d/percona-dev.list <<EOL
deb http://jenkins.percona.com/apt-repo/ @@DIST@@ main
deb-src http://jenkins.percona.com/apt-repo/ @@DIST@@ main
EOL
        sed -i "s:@@DIST@@:${DIST}:g" /etc/apt/sources.list.d/percona-dev.list
    fi
    wget -qO - http://jenkins.percona.com/apt-repo/8507EFA5.pub | apt-key add -
    return
}

get_cmake(){
    cd ${WORKDIR}
    local CMAKE_VERSION="$1"
    if [ "x$OS" = "xrpm" ]; then
        yum -y group install "Development Tools"
        yum -y remove cmake
        PATH=$PATH:/usr/local/bin
    else
        apt -y purge cmake*
        apt-get -y install build-essential
    fi
    wget -nv --no-check-certificate https://github.com/Kitware/CMake/releases/download/v${CMAKE_VERSION}/cmake-${CMAKE_VERSION}.tar.gz
    tar xf cmake-${CMAKE_VERSION}.tar.gz
    cd cmake-${CMAKE_VERSION}
    ./configure
    make
    make install
    hash -r
    cmake --version
    cd ${WORKDIR}
}

get_antlr4-runtime(){
    cd "${WORKDIR}"
    rm -rf antlr4
    git_clone_with_retry https://github.com/antlr/antlr4.git
    cd antlr4/runtime/Cpp
    git checkout 4.13.2
    mkdir -p build && mkdir -p run && cd build
    cmake .. -DANTLR4_INSTALL=1 -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DBUILD_SHARED_LIBS=ON -DCMAKE_SHARED_LINKER_FLAGS="-Wl,-rpath,\$ORIGIN -Wl,--enable-new-dtags"
    make -j8
    mkdir -p /opt/antlr4
    chmod a+w /opt/antlr4
    export DESTDIR=/opt/antlr4
    make install
}

get_protobuf(){
    MY_PATH=$(echo $PATH)
    if [ "x$OS" = "xrpm" ]; then
        if [ $RHEL -le 7 ]; then
            source /opt/rh/devtoolset-7/enable
            source /opt/rh/rh-python38/enable
        fi
    fi
    cd "${WORKDIR}"
    git clone "${PROTOBUF_REPO}"
    retval=$?
    if [ $retval != 0 ]
    then
        echo "There were some issues during repo cloning from github. Please retry one more time"
    fi
    cd protobuf
    git clean -fd
    git reset --hard
    git checkout "$PROTOBUF_BRANCH"
    git submodule update --init --recursive
    if [ "x$OS" = "xrpm" ]; then
        if [ $RHEL -le 7 ]; then
            source /opt/rh/devtoolset-7/enable
            source /opt/rh/rh-python38/enable
        fi
    fi
    cmake . -DCMAKE_CXX_STANDARD=14 -Dprotobuf_BUILD_SHARED_LIBS=ON -DABSL_PROPAGATE_CXX_STD=ON
    cmake --build .
    cmake --install .
    export PATH=$MY_PATH
    protoc --version
    cd ..
    ARCH=$(uname -m)
    if [ "x$ARCH" = "xaarch64" ]; then
        wget -nv https://github.com/protocolbuffers/protobuf/releases/download/v24.4/protoc-24.4-linux-aarch_64.zip
        unzip protoc-24.4-linux-aarch_64.zip
    else
        wget -nv https://github.com/protocolbuffers/protobuf/releases/download/v24.4/protoc-24.4-linux-x86_64.zip
        unzip protoc-24.4-linux-x86_64.zip
    fi
    #cp bin/protoc /usr/local/bin
    #cp -r -v include/*-lite* /usr/local/include
    return
}

get_database(){
    MY_PATH=$(echo $PATH)
    if [ "x$OS" = "xrpm" ]; then
        if [ $RHEL -le 7 ]; then
            source /opt/rh/devtoolset-7/enable
            source /opt/rh/rh-python38/enable
        fi
    fi
    cd "${WORKDIR}"
    if [ -d percona-server ]; then
        rm -rf percona-server
    fi
    git_clone_with_retry "${REPO}"
    retval=$?
    if [ $retval != 0 ]
    then
        echo "There were some issues during repo cloning from github, even after retries. Please retry one more time"
        exit 1
    fi
    repo_name=$(echo $REPO | awk -F'/' '{print $NF}' | awk -F'.' '{print $1}')
    cd $repo_name
    git clean -fd
    git reset --hard
    git checkout "$BRANCH"
    if [ $repo_name = "percona-server" ]; then
        git submodule init
        git submodule update
        patch -p0 < build-ps/rpm/mysql-5.7-sharedlib-rename.patch
        # The rename patch does not cover authentication_webauthn; without this the
        # plugin fails to link (-lperconaserverclient) and libfido2 is not bundled
        if [ -f libmysql/authentication_webauthn/CMakeLists.txt ]; then
            sed -i 's/^\(\s*\)perconaserverclient$/\1mysqlclient/' libmysql/authentication_webauthn/CMakeLists.txt
        fi
        if [[ $RHEL = 8 && ${SHELL_BRANCH:2:1} = 1 ]]; then
            sed -i 's:gcc-toolset-12:gcc-toolset-11:g' CMakeLists.txt
        fi
        #if [[ $RHEL = 9 && ${SHELL_BRANCH:0:1} = 9 ]]; then
        #    sed -i 's:gcc-toolset-14:gcc-toolset-13:g' CMakeLists.txt
        #fi
        if [ "x$OS_NAME" = "xnoble" ]; then
            sed -i 's:D_FORTIFY_SOURCE=2:D_FORTIFY_SOURCE=3:g' CMakeLists.txt
        fi
        if [ "x$OS_NAME" = "xresolute" ]; then
            export DEB_CPPFLAGS_STRIP="-D_FORTIFY_SOURCE=3"
        fi
        if [ ${SHELL_BRANCH:0:1} = 9 -o ${SHELL_BRANCH:0:1} = 2 ]; then
            pushd router/src/routing_guidelines/src
            /usr/bin/bison -t --no-lines --warnings=all,no-yacc,no-precedence --defines=parser.h --verbose -o parser.cc parser.yy
            ls
            popd
        fi
    fi
    mkdir bld
    BOOST_VER="1.77.0"
    #wget https://boostorg.jfrog.io/artifactory/main/release/${BOOST_VER}/source/boost_${BOOST_VER//[.]/_}.tar.gz
    wget -nv --no-check-certificate https://downloads.percona.com/downloads/packaging/boost/boost_${BOOST_VER//[.]/_}.tar.gz
    tar -xzf boost_${BOOST_VER//[.]/_}.tar.gz
    mkdir -p $WORKDIR/boost
    mv boost_${BOOST_VER//[.]/_}/* $WORKDIR/boost/
    rm -rf boost_${BOOST_VER//[.]/_} boost_${BOOST_VER//[.]/_}.tar.gz
    cd bld
    if [ "x$OS" = "xrpm" ]; then
        if [ $RHEL = 7 ]; then
            source /opt/rh/devtoolset-11/enable
        fi
        #if [ $RHEL = 8 ]; then
        #    if [ ${SHELL_BRANCH:2:1} = 1 ]; then
        #        source /opt/rh/gcc-toolset-11/enable
        #    else
        #        source /opt/rh/gcc-toolset-12/enable
        #    fi
        #fi
        if [ $RHEL = 6 ]; then
            cmake .. -DENABLE_DOWNLOADS=1 -DWITH_SSL=/usr/local/openssl11 -DWITH_ABSEIL=bundled -DWITH_BOOST=$WORKDIR/boost -DWITH_ZLIB=bundled -DWITH_COREDUMPER=OFF -DWITH_CURL=system
        else
            if [ $RHEL = 10 ]; then
                cmake .. \
                    $(if [ "${SHELL_BRANCH:2:1}" = "0" ]; then echo "\
                    -DBUILD_SHARED_LIBS=OFF \
                    -Dprotobuf_BUILD_SHARED_LIBS=OFF \
                    -DCMAKE_POSITION_INDEPENDENT_CODE=ON"; fi) \
                    -DCMAKE_CXX_COMPILER=/usr/bin/g++ \
                    -DENABLE_DOWNLOADS=1 \
                    -DWITH_SSL=system \
                    -DWITH_ABSEIL=bundled \
                    -DWITH_BOOST=$WORKDIR/boost \
                    -DWITH_ZLIB=bundled \
                    -DWITH_COREDUMPER=OFF \
                    -DWITH_CURL=system \
                    -DALLOW_NO_SSE42=1 \
                    -DWITH_ADMINAPI=OFF
            else
                cmake .. \
                    $(if [ "${SHELL_BRANCH:2:1}" = "0" ]; then echo "\
                    -DBUILD_SHARED_LIBS=OFF \
                    -Dprotobuf_BUILD_SHARED_LIBS=OFF \
                    -DCMAKE_POSITION_INDEPENDENT_CODE=ON"; fi) \
                    -DENABLE_DOWNLOADS=1 \
                    -DWITH_SSL=system \
                    -DWITH_PROTOBUF=bundled \
                    -DWITH_ABSEIL=bundled \
                    -DWITH_BOOST=$WORKDIR/boost \
                    -DWITH_ZLIB=bundled \
                    -DWITH_COREDUMPER=OFF \
                    -DWITH_CURL=system \
                    -DALLOW_NO_SSE42=1 \
                    -DWITH_ADMINAPI=OFF
            fi
        fi
    else
        cmake .. \
            $(if [ "${SHELL_BRANCH:2:1}" = "0" ]; then echo "\
            -DBUILD_SHARED_LIBS=OFF \
            -Dprotobuf_BUILD_SHARED_LIBS=OFF \
            -DCMAKE_POSITION_INDEPENDENT_CODE=ON"; fi) \
            -DENABLE_DOWNLOADS=1 \
            -DWITH_SSL=system \
            -DWITH_BOOST=$WORKDIR/boost \
            -DWITH_ABSEIL=bundled \
            -DWITH_ZLIB=bundled \
            -DWITH_COREDUMPER=OFF \
            -DWITH_CURL=system \
            -DALLOW_NO_SSE42=1 \
            -DWITH_ADMINAPI=OFF
    fi

    #if [ "x$OS_NAME" = "xresolute" ]; then
    #    sed -i '/FILE(GLOB BUNDLED_ABSEIL_LIBRARIES/a\    list(APPEND PROTOBUF_LIBRARIES ${BUNDLED_ABSEIL_LIBRARIES})'   ../cmake/protobuf.cmake
    #fi

    cmake --build . --target authentication_oci_client -j$(nproc) || exit 1
    cmake --build . --target mysqlclient -j$(nproc) || exit 1
    cmake --build . --target mysqlxclient -j$(nproc) || exit 1
    if [ ${SHELL_BRANCH:2:1} = 0 ]; then
        cmake --build . --target libprotobuf -j$(nproc) || exit 1
    else
        cmake --build . --target mysqlxclient_lite -j$(nproc) || exit 1
        cmake --build . --target mysqlxmessages_lite -j$(nproc) || exit 1
        cmake --build . --target libprotobuf-lite -j$(nproc) || exit 1
    fi
    cmake --build . --target gmock -j$(nproc)
    cmake --build . --target gmock_main -j$(nproc)
    cmake --build . -j$(nproc) --target \
        absl_bad_optional_access absl_bad_variant_access absl_base absl_city \
        absl_civil_time absl_cord absl_cord_internal absl_cordz_functions \
        absl_cordz_handle absl_cordz_info absl_crc32c absl_crc_cord_state \
        absl_crc_cpu_detect absl_crc_internal absl_debugging_internal \
        absl_demangle_internal absl_die_if_null absl_examine_stack \
        absl_exponential_biased absl_flags absl_flags_commandlineflag \
        absl_flags_commandlineflag_internal absl_flags_config absl_flags_internal \
        absl_flags_marshalling absl_flags_private_handle_accessor \
        absl_flags_program_name absl_flags_reflection absl_graphcycles_internal \
        absl_hash absl_hashtablez_sampler absl_int128 absl_leak_check \
        absl_log_entry absl_log_globals absl_log_initialize \
        absl_log_internal_check_op absl_log_internal_conditions \
        absl_log_internal_format absl_log_internal_globals \
        absl_log_internal_log_sink_set absl_log_internal_message \
        absl_log_internal_nullguard absl_log_internal_proto absl_log_severity \
        absl_log_sink absl_low_level_hash absl_malloc_internal absl_raw_hash_set \
        absl_raw_logging_internal absl_spinlock_wait absl_stacktrace absl_status \
        absl_statusor absl_str_format_internal absl_strerror absl_strings \
        absl_strings_internal absl_symbolize absl_synchronization \
        absl_throw_delegate absl_time absl_time_zone
    if [ ${SHELL_BRANCH:2:1} = 0 ]; then
        cmake --build . --target authentication_fido_client -j$(nproc) || exit 1
    fi
    cmake --build . --target authentication_ldap_sasl_client -j$(nproc) || exit 1
    cmake --build . --target authentication_kerberos_client -j$(nproc) || exit 1
    if [ ${SHELL_BRANCH:2:1} != 0 ]; then
        cmake --build . --target authentication_webauthn_client -j$(nproc) || exit 1
    fi
    if [ ${SHELL_BRANCH:0:1} = 9 -o ${SHELL_BRANCH:0:1} = 2 ]; then
        cmake --build . --target authentication_openid_connect_client -j$(nproc) || exit 1
        cmake --build . --target mysql_native_password -j$(nproc) || exit 1
        cmake --build . --target mysqlbinlog -j$(nproc) || exit 1
        cmake --build . --target mysql_binlog_event_standalone -j$(nproc) || exit 1
        cp -v ../router/src/routing_guidelines/src/parser.cc router/src/routing_guidelines/src/
    fi
    patchelf --debug --set-rpath '$ORIGIN' library_output_directory/lib*.so*
    cd $WORKDIR
    export PATH=$MY_PATH
    return
}

get_GraalVM(){
    if [ -f /etc/redhat-release ]; then
        RHEL=$(rpm --eval %rhel)
        ARCH=$(echo $(uname -m) | sed -e 's:i686:i386:g')
        OS_NAME="el$RHEL"
        OS="rpm"
    elif [ -f /etc/amazon-linux-release ]; then
        RHEL=$(rpm --eval %amzn)
        ARCH=$(echo $(uname -m) | sed -e 's:i686:i386:g')
        OS_NAME="amzn$RHEL"
        OS="rpm"
    else
        export ARCH=$(uname -m)
        export OS_NAME="$(lsb_release -sc)"
        export OS="deb"
    fi
    if [ "x$OS" = "xrpm" ]; then
        yum install -y zlib-devel
    else
        apt install -y zlib1g-dev
    fi

    cd ${WORKDIR}
    if [ x"$ARCH" = "xx86_64" ]; then
        wget -nv -q --no-check-certificate https://downloads.percona.com/downloads/packaging/polyglot-nativeapi-native-library-lje_23.0.1_x86_64_el8.tar.gz
        tar -xzf polyglot-nativeapi-native-library-lje_23.0.1_x86_64_el8.tar.gz
        rm -rf polyglot-nativeapi-native-library-lje_23.0.1_x86_64_el8.tar.gz
    else
#        if [ $RHEL = "8" ]; then
            wget -nv -q --no-check-certificate https://downloads.percona.com/downloads/packaging/polyglot-nativeapi-native-library-lje_23.0.1_aarch64_el8.tar.gz
            tar -xzf polyglot-nativeapi-native-library-lje_23.0.1_aarch64_el8.tar.gz
            rm -rf polyglot-nativeapi-native-library-lje_23.0.1_aarch64_el8.tar.gz
#        else
#            wget -q --no-check-certificate https://downloads.percona.com/downloads/packaging/polyglot-nativeapi-native-library-lje_23.0.1_aarch64_noble.tar.gz
#            tar -xzf polyglot-nativeapi-native-library-lje_23.0.1_aarch64_noble.tar.gz
#            rm -rf polyglot-nativeapi-native-library-lje_23.0.1_aarch64_noble.tar.gz
#        fi
    fi

    mkdir /tmp/polyglot-nativeapi-native-library
    cp -r polyglot-nativeapi-native-library/* /tmp/polyglot-nativeapi-native-library
}

get_v8(){
    DIST="$(lsb_release -sc)"
    cd ${WORKDIR}
    if [ x"$ARCH" = "xx86_64" ]; then
        wget -nv -q --no-check-certificate https://downloads.percona.com/downloads/packaging/v8_12.0.267.8.tar.gz
        tar -xzf v8_12.0.267.8.tar.gz
        rm -rf v8_12.0.267.8.tar.gz
    else
        if [ $RHEL = "8" ]; then
            wget -q --no-check-certificate https://downloads.percona.com/downloads/packaging/v8_10.9.194.10-arm64.tar.gz
            tar -xzf v8_10.9.194.10-arm64.tar.gz
            rm -rf v8_10.9.194.10-arm64.tar.gz
        elif [ "x${DIST}" = "xfocal" -o "x${DIST}" = "xbullseye" ]; then
            wget -q --no-check-certificate https://downloads.percona.com/downloads/packaging/v8_10.9.194.10-arm64.tar.gz
            tar -xzf v8_10.9.194.10-arm64.tar.gz
            rm -rf v8_10.9.194.10-arm64.tar.gz
        else
            wget -q --no-check-certificate https://downloads.percona.com/downloads/packaging/v8_12.0.267.8-arm64.tar.gz
            tar -xzf v8_12.0.267.8-arm64.tar.gz
            rm -rf v8_12.0.267.8-arm64.tar.gz
        fi
    fi
}

get_sources(){
    #(better to execute on ubuntu)
    cd "${WORKDIR}"
    if [ "${SOURCE}" = 0 ]
    then
        echo "Sources will not be downloaded"
        return 0
    fi
    #build_ssh
    if [ "x$OS" = "xrpm" ]; then
        if [ $RHEL != 8 ] && [ $RHEL != 2023 ]; then
            source /opt/rh/devtoolset-7/enable
            source /opt/rh/rh-python38/enable
        fi
    fi
    git_clone_with_retry "$SHELL_REPO"
    retval=$?
    if [ $retval != 0 ]
    then
        echo "There were some issues during repo cloning from github, even after retries. Please retry one more time"
        exit 1
    fi
    REVISION=$(git rev-parse --short HEAD)
    cd mysql-shell
    if [ ! -z "$SHELL_BRANCH" ]
    then
        git reset --hard
        git clean -xdf
        git checkout tags/"$SHELL_BRANCH" 2>/dev/null
        if [ $? != 0 ]; then
            echo "Tag $SHELL_BRANCH not found, trying to checkout as a branch"
            git checkout "$SHELL_BRANCH"
            if [ $? != 0 ]; then
                echo "Could not checkout $SHELL_BRANCH as either a tag or a branch"
                exit 1
            fi
        fi
        if [[ ${SHELL_BRANCH:0:1} = 9 || ${SHELL_BRANCH:0:1} = 2 ]]; then
            echo "Appling a patch"
            #curl -L https://github.com/mysql/mysql-shell/compare/9.7...kamil-holubicki:mysql-shell:PS-10413_and_PS-10416_9.7.patch -o PS-10413.patch
            #git apply --stat PS-10413.patch
            #patch -p1 -N --fuzz=3 < PS-10413.patch
        fi
    fi
    if [ -f MYSQL_VERSION ]; then
        source MYSQL_VERSION
        SHELL_BRANCH="${MYSQL_VERSION_MAJOR}.${MYSQL_VERSION_MINOR}.${MYSQL_VERSION_PATCH}"
    fi
    if [ -z "${DESTINATION:-}" ]; then
        export DESTINATION=experimental
    fi
    echo "REVISION=${REVISION}" >> ../mysql-shell.properties
    BRANCH_NAME="${BRANCH}"
    echo "BRANCH_NAME=${BRANCH_NAME}" >> ../mysql-shell.properties
    export PRODUCT='mysql-shell'
    echo "PRODUCT=mysql-shell" >> ../mysql-shell.properties
    echo "SHELL_BRANCH=${SHELL_BRANCH}" >> ../mysql-shell.properties
    echo "RPM_RELEASE=${RPM_RELEASE}" >> ../mysql-shell.properties
    echo "DEB_RELEASE=${DEB_RELEASE}" >> ../mysql-shell.properties

    echo "DESTINATION=${DESTINATION}" >> ../mysql-shell.properties
    TIMESTAMP=$(date "+%Y%m%d-%H%M%S")
    echo "UPLOAD=UPLOAD/${DESTINATION}/BUILDS/mysql-shell/mysql-shell-80/${SHELL_BRANCH}/${TIMESTAMP}" >> ../mysql-shell.properties
    #sed -i 's:STRING_PREPEND:#STRING_PREPEND:g' CMakeLists.txt
    #sed -i 's:3.8:3.6:g' packaging/debian/CMakeLists.txt
    #sed -i 's:3.8:3.6:g' packaging/rpm/mysql-shell.spec.in
    #if [ ${SHELL_BRANCH:2:1} = 0 ]; then
    #    curl -L -o exeutils.patch https://github.com/percona/mysql-shell-packaging/raw/refs/heads/main/exeutils.cmake-8.0.42.patch
    #else
    #    curl -L -o exeutils.patch https://github.com/percona/mysql-shell-packaging/raw/refs/heads/main/exeutils.cmake-8.4.4.patch
    #fi
    #patch -d cmake < exeutils.patch
    #if [ ${SHELL_BRANCH:2:1} = 0 && ${SHELL_BRANCH:4:2} < 40 ]; then
    #    sed -i 's:execute_patchelf:# execute_patchelf:g' cmake/exeutils.cmake
    #else
        sed -i 's:set(\"\${ARG_OUT_COMMAND}\" ${PATCHELF_EXECUTABLE}:#set(\"\${ARG_OUT_COMMAND}\" ${PATCHELF_EXECUTABLE}:g' cmake/exeutils.cmake
        sed -i '/create a dependency, so that files/i \if(NOT TARGET \"${COPY_TARGET}\")' cmake/exeutils.cmake
        #sed -i '0,/add_custom_target/{s/add_custom_target/if(NOT TARGET \"${COPY_TARGET}\")\nadd_custom_target/}' cmake/exeutils.cmake
        sed -i '/APPEND COPIED_BINARIES/a endif()' cmake/exeutils.cmake
    #fi
    sed -i 's:quilt:native:g' packaging/debian/source/format
    
    if [ "x$OS" = "xdeb" ]; then
        cd packaging/debian/
        if [ "x${OS_NAME}" = "xresolute" ]; then
            cmake . -DBUNDLED_ANTLR_DIR="/opt/antlr4/usr/local" -DBUNDLED_PYTHON_DIR="/usr/local/python312" -DCMAKE_POLICY_VERSION_MINIMUM=3.5
        else
            cmake . -DBUNDLED_ANTLR_DIR="/opt/antlr4/usr/local" -DBUNDLED_PYTHON_DIR="/usr/local/python312"
        fi
        cd ../../
        cmake . -DBUILD_SOURCE_PACKAGE=1 -G 'Unix Makefiles' -DCMAKE_BUILD_TYPE=RelWithDebInfo -DWITH_SSL=system -DPACKAGE_YEAR=$(date +%Y) -DHAVE_PYTHON=1 -DBUNDLED_PYTHON_DIR="/usr/local/python312" -DPYTHON_INCLUDE_DIRS="/usr/local/python312/include/python3.12" -DPYTHON_LIBRARIES="/usr/local/python312/lib/libpython3.12.so" -DBUNDLED_ANTLR_DIR="/opt/antlr4/usr/local"
    else
        cmake . -DBUILD_SOURCE_PACKAGE=1 -G 'Unix Makefiles' -DCMAKE_BUILD_TYPE=RelWithDebInfo -DWITH_SSL=system -DPACKAGE_YEAR=$(date +%Y)
    fi
    sed -i 's/-src//g' CPack*
    cpack -G TGZ --config CPackSourceConfig.cmake
    mkdir $WORKDIR/source_tarball
    mkdir $CURDIR/source_tarball
    TAR_NAME=$(ls mysql-shell*.tar.gz)
    cp mysql-shell*.tar.gz $WORKDIR/source_tarball/percona-${TAR_NAME}
    cp mysql-shell*.tar.gz $CURDIR/source_tarball/percona-${TAR_NAME}
    cd $CURDIR
    rm -rf mysql-shell
    return
}

build_oci_sdk(){
    rm -rf oci-python-sdk
    git_clone_with_retry https://github.com/oracle/oci-python-sdk.git
    cd oci-python-sdk/
    git checkout v2.6.2
    if [ "x$OS_NAME" = "buster" ]; then
        $PWD/.local/bin/virtualenv oci_sdk
    else
        virtualenv oci_sdk
    fi
    . oci_sdk/bin/activate
    if [ "x$OS" = "xdeb" ]; then
        if [ "x${DIST}" = "xbuster" -o "x${DIST}" = "xfocal" -o "x${DIST}" = "xbookworm" -o "x${DIST}" = "xnoble" -o "x${DIST}" = "xtrixie" -o "x${DIST}" = "xresolute" ]; then
            pip3 install -r requirements.txt
            pip3 install -e .
        else
            pip install --upgrade pip
            pip install -r requirements.txt
            pip install -e .
        fi
    else
        if [ $RHEL = 7 ]; then
            pip install --upgrade pip
            pip install -r requirements.txt
            pip install certifi || true
            pip install -e .
        else
                pip3 install -r requirements.txt
                pip3 install -e .
                pip3 install certifi || true
                pip3 uninstall -y cffi
        fi
    fi
    # always ship the latest pip (and its vendored msgpack/urllib3), msgpack and urllib3 in the bundled OCI SDK
    pip install --upgrade pip msgpack urllib3
    rm -f /oci_sdk/.gitignore
    mv oci_sdk ${WORKDIR}/
    cd ../
}

get_system(){
    if [ -f /etc/redhat-release ]; then
        RHEL=$(rpm --eval %rhel)
        ARCH=$(echo $(uname -m) | sed -e 's:i686:i386:g')
        OS_NAME="el$RHEL"
        OS="rpm"
     elif [ -f /etc/amazon-linux-release ]; then
        RHEL=$(rpm --eval %amzn)
        ARCH=$(echo $(uname -m) | sed -e 's:i686:i386:g')
        OS_NAME="amzn$RHEL"
        OS="rpm"
    else
        export ARCH=$(uname -m)
        export OS_NAME="$(lsb_release -sc)"
        export OS="deb"
    fi
    GLIBC_VERSION=$(ldd --version | head -1 | awk {'print substr($4, 0, 4)'})
    return
}

build_openssl(){
    if [ -n "$1" ]; then
        version="$1"
    else
        version="1_1_1q"
    fi
    cd ${WORKDIR}
    if [ ${version:0:1} -eq "1" ]; then
        fullversion="OpenSSL_${version}"
    else
        fullversion="openssl-${version}"
    fi
    if [ ${version:0:1} -eq "3" ]; then
        wget -nv --no-check-certificate https://github.com/openssl/openssl/releases/download/${fullversion}/${fullversion}.tar.gz
        tar -xvzf ${fullversion}.tar.gz
        cd ${fullversion}/
    else
        wget -nv --no-check-certificate https://github.com/openssl/openssl/archive/${fullversion}.tar.gz
        tar -xvzf ${fullversion}.tar.gz
        cd openssl-${fullversion}/
    fi
    ./config --prefix=/usr/local --openssldir=/usr/local/openssl shared zlib
    make -j4
    make install
    cd ../
    rm -rf ${fullversion}.tar.gz openssl-${fullversion}
    echo "/usr/local/openssl/lib" > /etc/ld.so.conf.d/openssl-${version}.conf
    echo "/usr/local/openssl/lib64" >> /etc/ld.so.conf.d/openssl-${version}.conf
    #echo "include ld.so.conf.d/*.conf" >> /etc/ld.so.conf
    ldconfig -v
    mv -f /bin/openssl /bin/openssl.backup
    ln -s /usr/local/openssl/bin/openssl /bin/openssl
    openssl version
}

build_python(){
    get_system
    cd ${WORKDIR}
    if [ "x$OS" = "xrpm" ]; then
        pversion="3.11.18"
    else # OS=deb
        pversion="3.12.16"
    fi
    arraypversion=(${pversion//\./ })
    wget -nv --no-check-certificate https://www.python.org/ftp/python/${pversion}/Python-${pversion}.tgz
    tar xzf Python-${pversion}.tgz
    cd Python-${pversion}
    if [ "x$OS" = "xrpm" ]; then
        if [ $RHEL -le 7 ]; then
            sed -i 's/SSL=\/usr\/local\/ssl/SSL=\/usr\/local\/openssl/g' Modules/Setup
        fi
        #if [ $RHEL -le 8 -o $RHEL = 9 -o $RHEL = 10 ]; then
        #    sed -i '210 s/^##*//' Modules/Setup
        #    sed -i '214,217 s/^##*//' Modules/Setup
        #else
        #    sed -i '206 s/^##*//' Modules/Setup
        #    sed -i '210,213 s/^##*//' Modules/Setup
        #fi
    fi
    if [ "x$OS" = "xrpm" ]; then
        if [ $RHEL -le 7 ]; then
            ./configure --prefix=/usr/local/python311 --with-openssl=/usr/local/openssl --with-system-ffi --enable-shared LDFLAGS=-Wl,-rpath=/usr/local/python311/lib
        elif [ $RHEL = 9 -o $RHEL = 10 -o $RHEL = 2023 ]; then
            ./configure --prefix=/usr/local/python311 --with-openssl=/usr --with-openssl-rpath=auto --with-system-ffi --enable-shared LDFLAGS=-Wl,-rpath=/usr/local/python311/lib
        else # el8
            ./configure --prefix=/usr/local/python311 --with-system-ffi --enable-shared LDFLAGS=-Wl,-rpath=/usr/local/python311/lib
        fi
    else
        ./configure --prefix=/usr/local/python312 --with-system-ffi --enable-shared LDFLAGS=-Wl,-rpath=/usr/local/python312/lib
    fi
    make
    make altinstall
    bash -c "echo /usr/local/python3${arraypversion[1]}/lib > /etc/ld.so.conf.d/python-3.${arraypversion[1]}.conf"
    bash -c "echo /usr/local/python3${arraypversion[1]}/lib64 >> /etc/ld.so.conf.d/python-3.${arraypversion[1]}.conf"
    ldconfig -v
    if [[ "x$OS_NAME" = "xbookworm" || "x$OS_NAME" = "xnoble" || "x$OS_NAME" = "xtrixie" || "x$OS_NAME" = "xresolute" ]]; then
        update-alternatives --remove-all python3
        update-alternatives --install /usr/bin/python3 python3 /usr/local/python3${arraypversion[1]}/bin/python3.${arraypversion[1]} 100
        update-alternatives --remove-all pip3
        update-alternatives --install /usr/bin/pip3 pip3 /usr/local/python3${arraypversion[1]}/bin/pip3 100
        cp /usr/local/python312/lib/libpython3.12.so.1.0 /usr/lib/x86_64-linux-gnu/
        sed -i 's:/usr/bin/python3 -Es:/usr/bin/python3.12 -Es:' /usr/bin/lsb_release
        if [ "x$OS_NAME" = "xbionic" ]; then
            sed -i 's:/usr/bin/python3 -Es:/usr/bin/python3.6 -Es:' /usr/bin/lsb_release
        fi
        if [ "x$OS_NAME" = "xbuster" ]; then
            sed -i 's:/usr/bin/python3 -Es:/usr/bin/python3.7 -Es:' /usr/bin/lsb_release
        fi
    fi
    cd ../
    python3 -m site
    /usr/local/python3${arraypversion[1]}/bin/python3.${arraypversion[1]} -m site
    /usr/local/python3${arraypversion[1]}/bin/python3.${arraypversion[1]} -m pip install --upgrade pip
    /usr/local/python3${arraypversion[1]}/bin/python3.${arraypversion[1]} -m pip install pyyaml
    /usr/local/python3${arraypversion[1]}/bin/python3.${arraypversion[1]} -m pip install certifi
    /usr/local/python3${arraypversion[1]}/bin/python3.${arraypversion[1]} -m pip install virtualenv
    /usr/local/python3${arraypversion[1]}/bin/python3.${arraypversion[1]} -m pip install --upgrade virtualenv
    /usr/local/python3${arraypversion[1]}/bin/python3.${arraypversion[1]} -m pip install cryptography
    /usr/local/python3${arraypversion[1]}/bin/python3.${arraypversion[1]} -m pip install oci
    /usr/local/python3${arraypversion[1]}/bin/python3.${arraypversion[1]} -m pip install "setuptools>=82.0.0"
    /usr/local/python3${arraypversion[1]}/bin/python3.${arraypversion[1]} -m pip install --upgrade setuptools
    /usr/local/python3${arraypversion[1]}/bin/python3.${arraypversion[1]} -m pip install --upgrade msgpack urllib3
    /usr/local/python3${arraypversion[1]}/bin/python3.${arraypversion[1]} -m pip uninstall -y cffi
    # remove wheels only from the bundled Python; system wheels (e.g. /usr/share/python3-wheels)
    # are required by the system virtualenv used in build_oci_sdk
    find /usr/local/python3${arraypversion[1]} -type f -name "*.whl" -exec rm -vf {} \;
    # pip is not needed at runtime and carries its own vendored (often outdated) copies of
    # msgpack, urllib3, setuptools etc. that security scanners flag, so drop it from the bundled Python
    /usr/local/python3${arraypversion[1]}/bin/python3.${arraypversion[1]} -m pip uninstall -y pip
    rm -rf /usr/local/python3${arraypversion[1]}/lib/python3.${arraypversion[1]}/site-packages/pip
}

install_deps() {
    if [ $INSTALL = 0 ]
    then
        echo "Dependencies will not be installed"
        return;
    fi
    if [ ! $( id -u ) -eq 0 ]
    then
        echo "It is not possible to instal dependencies. Please run as root"
        exit 1
    fi
    CURPLACE=$(pwd)
    if [ "x$OS" = "xrpm" ]; then
        ARCH=$(echo $(uname -m) | sed -e 's:i686:i386:g')
        if [ $RHEL = 8 -o $RHEL = 7 ]; then
            if [ x"$ARCH" = "xx86_64" ]; then
                sed -i 's/mirrorlist/#mirrorlist/g' /etc/yum.repos.d/CentOS-*
                sed -i 's|#\s*baseurl=http://mirror.centos.org|baseurl=http://vault.centos.org|g' /etc/yum.repos.d/CentOS-*
            else
                dnf -y install yum
                yum -y install yum-utils
                yum-config-manager --enable ol${RHEL}_codeready_builder
            fi
        fi
        if [ $RHEL = 9 -o $RHEL = 10 -o $RHEL = 2023 ]; then
            dnf -y install yum
            yum -y install yum-utils
            if [ x"$RHEL" != "x2023" ]; then
                yum-config-manager --enable ol${RHEL}_codeready_builder
            fi
        else
            if [ x"$ARCH" = "xx86_64" -a x"$RHEL" = "x8" ]; then
                # add_percona_yum_repo
                curl -O https://downloads.percona.com/downloads/packaging/rpcgen-1.4-1.fc29.x86_64.rpm
                curl -O https://downloads.percona.com/downloads/packaging/gperf-3.1-6.el8.x86_64.rpm
                curl -O https://downloads.percona.com/downloads/packaging/MySQL-python-1.3.6-3.el8.x86_64.rpm
                yum -y install ./rpcgen-1.4-1.fc29.x86_64.rpm
                yum -y install ./gperf-3.1-6.el8.x86_64.rpm
                yum -y install ./MySQL-python-1.3.6-3.el8.x86_64.rpm
            fi
        fi
        if [ $RHEL = 8 -o $RHEL = 9 -o $RHEL = 10 -o $RHEL=2023 ]; then
            yum -y install dnf-plugins-core
            if [ "x$RHEL" = "x8" ]; then
                yum config-manager --set-enabled PowerTools || yum config-manager --set-enabled powertools
                subscription-manager repos --enable codeready-builder-for-rhel-${RHEL}-x86_64-rpms
            fi
            if [ $RHEL = 10 ]; then
                yum -y install https://dl.fedoraproject.org/pub/epel/epel-release-latest-10.noarch.rpm
                yum -y install libssh2 libssh2-devel
            elif [ $RHEL = 2023 ]; then
                yum -y install libssh libssh-devel
            else
                yum -y install epel-release
                yum -y install libssh libssh-devel
            fi
            yum -y install git wget
            yum -y install binutils tar rpm-build rsync bison glibc glibc-devel libstdc++-devel libtirpc-devel make openssl-devel pam-devel perl perl-JSON perl-Memoize
            yum -y install automake autoconf jemalloc jemalloc-devel
            yum -y install libaio-devel ncurses-devel numactl-devel readline-devel time
            yum -y install rpcgen
            yum -y install automake m4 libtool zip rpmlint
            yum -y install gperf ncurses-devel perl
            yum -y install libcurl-devel
            yum -y install perl-Env perl-Data-Dumper perl-JSON perl-Digest perl-Digest-MD5 perl-Digest-Perl-MD5 || true
            yum -y install libicu-devel git
            yum -y install python3-virtualenv || true
            yum -y install openldap-devel
            yum -y install cyrus-sasl-devel cyrus-sasl-scram
            yum -y install cmake
            yum -y install libcmocka-devel
            yum -y install libffi-devel
            # needed to build _bz2, _lzma and _sqlite3 modules of the bundled Python
            yum -y install bzip2-devel xz-devel sqlite-devel
            yum -y install libuuid-devel pkgconf-pkg-config
            yum -y install patchelf
            yum -y install libudev-devel
            if [ "x$RHEL" = "x8" ]; then
                yum -y install MySQL-python
                if [[ ${SHELL_BRANCH:0:1} = 9 || ${SHELL_BRANCH:0:1} = 2 ]]; then
                    yum -y install gcc-toolset-14-gcc gcc-toolset-14-gcc-c++ gcc-toolset-14-binutils # gcc-toolset-10-annobin
                    yum -y install gcc-toolset-14-annobin-annocheck gcc-toolset-14-annobin-plugin-gcc
                    update-alternatives --install /usr/bin/gcc gcc /opt/rh/gcc-toolset-14/root/bin/gcc 80
                    update-alternatives --install /usr/bin/c++ c++ /opt/rh/gcc-toolset-14/root/bin/c++ 80
                    update-alternatives --install /usr/bin/g++ g++ /opt/rh/gcc-toolset-14/root/bin/g++ 80
                    yum -y install gcc-toolset-13-gcc gcc-toolset-13-gcc-c++ gcc-toolset-13-binutils
                else
                    yum -y install gcc-toolset-12-gcc gcc-toolset-12-gcc-c++ gcc-toolset-12-binutils
                    yum -y install gcc-toolset-12-annobin-annocheck gcc-toolset-12-annobin-plugin-gcc
                    update-alternatives --install /usr/bin/gcc gcc /opt/rh/gcc-toolset-12/root/bin/gcc 80
                    update-alternatives --install /usr/bin/c++ c++ /opt/rh/gcc-toolset-12/root/bin/c++ 80
                    update-alternatives --install /usr/bin/g++ g++ /opt/rh/gcc-toolset-12/root/bin/g++ 80
                fi
                dnf install -y libarchive #required for build_ssh if cmake =< 8.20.2-4
                # bug https://github.com/openzfs/zfs/issues/14386
                if [ ${SHELL_BRANCH:0:1} = 8 && ${SHELL_BRANCH:2:1} = 0 ]; then
                    pushd /opt/rh/gcc-toolset-11/root/usr/lib/gcc/${ARCH}-redhat-linux/11/plugin/
                else
                    pushd /opt/rh/gcc-toolset-12/root/usr/lib/gcc/${ARCH}-redhat-linux/12/plugin/
                fi
                ln -s annobin.so gcc-annobin.so
                popd
            fi
            if [ $RHEL = 9 -o $RHEL = 10 -o $RHEL = 2023 ]; then
                yum -y install krb5-devel
                yum -y install zlib zlib-devel
                if [ $RHEL = 9 ]; then
                    mv /usr/bin/cc /usr/bin/cc.orig
                    mv /usr/bin/gcc /usr/bin/gcc.orig
                    mv /usr/bin/c++ /usr/bin/c++.orig
                    mv /usr/bin/g++ /usr/bin/g++.orig
                    if [ ${SHELL_BRANCH:0:1} = 9 -o ${SHELL_BRANCH:0:1} = 2 ]; then
                        yum -y install gcc-toolset-14-gcc gcc-toolset-14-gcc-c++ gcc-toolset-14-binutils gcc-toolset-14-annobin-annocheck gcc-toolset-14-annobin-plugin-gcc
                        update-alternatives --install /usr/bin/cc cc /opt/rh/gcc-toolset-14/root/bin/cc 80
                        update-alternatives --install /usr/bin/gcc gcc /opt/rh/gcc-toolset-14/root/bin/gcc 80
                        update-alternatives --install /usr/bin/c++ c++ /opt/rh/gcc-toolset-14/root/bin/c++ 80
                        update-alternatives --install /usr/bin/g++ g++ /opt/rh/gcc-toolset-14/root/bin/g++ 80
                    else
                        yum -y install gcc-toolset-12-gcc gcc-toolset-12-gcc-c++ gcc-toolset-12-binutils gcc-toolset-12-annobin-annocheck gcc-toolset-12-annobin-plugin-gcc
                        update-alternatives --install /usr/bin/cc cc /opt/rh/gcc-toolset-12/root/bin/cc 80
                        update-alternatives --install /usr/bin/gcc gcc /opt/rh/gcc-toolset-12/root/bin/gcc 80
                        update-alternatives --install /usr/bin/c++ c++ /opt/rh/gcc-toolset-12/root/bin/c++ 80
                        update-alternatives --install /usr/bin/g++ g++ /opt/rh/gcc-toolset-12/root/bin/g++ 80
                    fi
                else
                    yum -y install gcc gcc-c++
                fi
            fi
            build_python
            #build_oci_sdk
        else
            yum -y install git
            yum -y install gcc openssl-devel bzip2-devel libffi libffi-devel
            yum -y install https://repo.percona.com/prel/yum/release/latest/RPMS/x86_64/percona-release-1.0-27.noarch.rpm
            yum -y install epel-release
            yum -y install git numactl-devel rpm-build gcc-c++ gperf ncurses-devel perl readline-devel openssl-devel jemalloc 
            yum -y install time zlib-devel libaio-devel bison cmake pam-devel libeatmydata jemalloc-devel
            yum -y install perl-Time-HiRes libcurl-devel openldap-devel unzip wget libcurl-devel
            yum -y install perl-Env perl-Data-Dumper perl-JSON MySQL-python perl-Digest perl-Digest-MD5 perl-Digest-Perl-MD5 || true
            yum -y install libicu-devel automake m4 libtool python-devel zip rpmlint
            yum -y install libcmocka-devel
            yum -y install libuuid-devel pkgconf-pkg-config
            yum -y install patchelf
            until yum -y install centos-release-scl; do
                echo "waiting"
                sleep 1
            done
            if [ "x$RHEL" = "x7" ]; then
                sed -i 's/mirrorlist/#mirrorlist/g' /etc/yum.repos.d/CentOS-SCLo-*
                sed -i 's|#\s*baseurl=http://mirror.centos.org|baseurl=http://vault.centos.org|g' /etc/yum.repos.d/CentOS-SCLo-*
                yum -y --enablerepo=centos-sclo-rh-testing install devtoolset-11 devtoolset-11-gcc-c++ devtoolset-11-binutils devtoolset-11-valgrind devtoolset-11-valgrind-devel devtoolset-11-libatomic-devel
                yum -y --enablerepo=centos-sclo-rh-testing install devtoolset-11-libasan-devel devtoolset-11-libubsan-devel
                scl enable devtoolset-11 bash
                rm -f /usr/bin/cmake
                cp -p /usr/bin/cmake3 /usr/bin/cmake
            fi
            yum -y install gcc-c++ devtoolset-7-gcc* devtoolset-7-binutils cmake3
            yum -y install rh-python38 rh-python38-devel rh-python38-pip
            yum -y install cyrus-sasl-devel cyrus-sasl-scram
            yum -y install krb5-devel

            alternatives --install /usr/local/bin/cmake cmake /usr/bin/cmake 10 \
--slave /usr/local/bin/ctest ctest /usr/bin/ctest \
--slave /usr/local/bin/cpack cpack /usr/bin/cpack \
--slave /usr/local/bin/ccmake ccmake /usr/bin/ccmake 
            alternatives --install /usr/local/bin/cmake cmake /usr/bin/cmake3 20 \
--slave /usr/local/bin/ctest ctest /usr/bin/ctest3 \
--slave /usr/local/bin/cpack cpack /usr/bin/cpack3 \
--slave /usr/local/bin/ccmake ccmake /usr/bin/ccmake3 
            alternatives --display cmake

            source /opt/rh/rh-python38/enable
            python3 -m pip install --upgrade pip
            python3 -m pip install pyyaml
            python3 -m pip install certifi
            python3 -m pip install virtualenv
            python3 -m pip install setuptools
            python3 -m pip install --upgrade setuptools
        fi
        if [ "x$RHEL" = "x6" ]; then
            percona-release enable tools testing
            yum -y install Percona-Server-shared-56
            yum install -y percona-devtoolset-gcc percona-devtoolset-binutils python-devel percona-devtoolset-gcc-c++ percona-devtoolset-libstdc++-devel percona-devtoolset-valgrind-devel
            sed -i "668s:(void:(const void:" /usr/include/openssl/bio.h
            build_openssl
            build_python
        fi
        if [ "x$RHEL" = "x7" ]; then
            sed -i '/#!\/bin\/bash/a exit 0' /usr/lib/rpm/brp-python-bytecompile
            #build_openssl
            build_python
	    sed -i 's:python :python2 :' /usr/bin/yum
	    sed -i 's:python:python2 :' /usr/libexec/urlgrabber-ext-down
        fi
        if [ "x$RHEL" = "x6" ]; then
            pip3 install --upgrade pip
            pip3 install virtualenv
            build_oci_sdk
        elif [ "x$RHEL" = "x7" ]; then
            python3 -m pip install --upgrade pip
            python3 -m pip install pyyaml
            python3 -m pip install certifi
            python3 -m pip install virtualenv
            python3 -m pip install setuptools
            python3 -m pip install --upgrade setuptools
            build_oci_sdk
            #get_cmake 3.14.7
            source /opt/rh/devtoolset-7/enable
            g++ --version
        fi
    else #========================================> OS: deb
        export DIST="$(. /etc/os-release && echo "$VERSION_CODENAME")"
        if [ "${DIST}" == "bullseye" ]; then
            sed -i -E '/bullseye(-security|-updates)?[[:space:]]/d' /etc/apt/sources.list
cat <<'EOF' | tee -a /etc/apt/sources.list
deb [check-valid-until=no] http://snapshot.debian.org/archive/debian/20260830T000000Z/ bullseye main
deb [check-valid-until=no] http://snapshot.debian.org/archive/debian/20260830T000000Z/ bullseye-updates main
deb [check-valid-until=no] http://snapshot.debian.org/archive/debian-security/20260830T000000Z/ bullseye-security main
EOF
        fi
        apt-get update
        sleep 20
        apt-get -y install dirmngr || true
        apt-get -y install lsb-release wget curl gnupg2 git
        wget --no-check-certificate https://repo.percona.com/apt/percona-release_latest.$(lsb_release -sc)_all.deb && dpkg -i percona-release_latest.$(lsb_release -sc)_all.deb
        percona-release enable tools testing
        export DEBIAN_FRONTEND="noninteractive"
        until apt-get update; do
            sleep 10
            echo "waiting"
        done
        apt-get -y purge eatmydata || true
        apt-get -y install psmisc
        apt-get -y install libsasl2-modules:amd64 || apt-get -y install libsasl2-modules
        apt-get -y install dh-systemd || true
        apt-get -y install curl bison cmake perl libaio-dev libldap2-dev libwrap0-dev gdb unzip gawk lsb-release libmecab-dev libncurses5-dev libreadline-dev libpam-dev zlib1g-dev libcurl4-openssl-dev libnuma-dev libjemalloc-dev libc6-dbg valgrind libjson-perl libsasl2-dev libmecab2 mecab mecab-ipadic libicu-dev build-essential devscripts doxygen doxygen-gui graphviz rsync autotools-dev autoconf automake debconf debhelper fakeroot libtool pkg-config zip patchelf libsasl2-modules-gssapi-mit libkrb5-dev libz-dev libgcrypt-dev libssl-dev libcmocka-dev g++ libantlr4-runtime-dev uuid-dev libudev-dev libbsd-dev libssh-4 libssh-dev binutils
        if [ x"${DIST}" = "xfocal" -o "x${DIST}" = "xbookworm" -o "x${DIST}" = "xtrixie" -o "x${DIST}" = "xresolute" ]; then
            apt-get -y install gcc-11 g++-11
            update-alternatives --install /usr/bin/gcc gcc /usr/bin/gcc-11 100 --slave /usr/bin/g++ g++ /usr/bin/g++-11 --slave /usr/bin/gcov gcov /usr/bin/gcov-11
        else
            apt-get -y install gcc g++
        fi
        if [ "x${DIST}" = "xbullseye" ]; then
            apt-get -y install libssh2-1-dev
        fi
        if [ "x${DIST}" = "xbookworm" -o "x${DIST}" = "xnoble" -o "x${DIST}" = "xtrixie" -o "x${DIST}" = "xresolute" ]; then
            apt-get -y install python3-virtualenv libtirpc-dev
        fi
        if [ "x${DIST}" = "xstretch" ]; then
            echo "deb http://ftp.us.debian.org/debian/ jessie main contrib non-free" >> /etc/apt/sources.list
            apt-get update
            apt-get -y install gcc-4.9 g++-4.9
            sed -i 's;deb http://ftp.us.debian.org/debian/ jessie main contrib non-free;;' /etc/apt/sources.list
            apt-get update
        elif [ "x${DIST}" = "xfocal" -o "x${DIST}" = "xjammy" -o "x${DIST}" = "xnoble" -o "x${DIST}" = "xbookworm" -o "x${DIST}" = "xtrixie" -o "x${DIST}" = "xresolute" ]; then
            apt-get -y install python3-mysqldb
        else
            apt-get -y install python-mysqldb
            apt-get -y install gcc-4.8 g++-4.8
        fi
        apt-get -y install python python-dev
        apt-get -y install python27-dev
        apt-get -y install python3 python3-pip
        apt-get -y install python3-dev || true
        apt-get -y install libffi-dev || true
        # needed to build _bz2, _lzma and _sqlite3 modules of the bundled Python
        apt-get -y install libbz2-dev liblzma-dev libsqlite3-dev || true
        PIP_UTIL="pip3"
        if [ "x${DIST}" = "xnoble" -o "x${DIST}" = "xbookworm" -o "x${DIST}" = "xtrixie" -o "x${DIST}" = "xresolute" ]; then
            apt-get -y install pipx
            PIP_UTIL="pipx"
        fi
        if [ "x${DIST}" = "xxenial" ]; then
            update-alternatives --install /usr/bin/python python /usr/bin/python3 1
            update-alternatives --install /usr/bin/pip pip /usr/bin/pip3 1
            curl  https://bootstrap.pypa.io/pip/2.7/get-pip.py -o get-pip.py
            python get-pip.py
        fi
        if [ "x${DIST}" = "xstretch" ]; then
            PIP_UTIL="pip"
            if [ ! -f /usr/bin/pip ]; then
                ln -s /usr/bin/pip3 /usr/bin/pip
            fi
            apt-get -y install libz-dev libgcrypt-dev libssl-dev libcmocka-dev g++
            #build_ssh
        fi
        if [ "x${DIST}" = "xfocal" -o "x${DIST}" = "xjammy" -o "x${DIST}" = "xbullseye"]; then
            ${PIP_UTIL} install --upgrade pip
        fi
        ${PIP_UTIL} install virtualenv || pip install virtualenv || pip3 install virtualenv || true
        build_oci_sdk
        if [ "x${DIST}" = "xfocal" ]; then
            get_cmake 3.17.5
        fi
        if [ "x${DIST}" = "xbionic" -o "x${DIST}" = "xbuster" ]; then
            #build_ssh
            get_cmake 3.16.3
        fi
        build_python
        ln -s /usr/local/python3.11/lib /usr/lib/python3.11
    fi
    if [ ! -d /usr/local/percona-subunit2junitxml ]; then
        cd /usr/local
        git_clone_with_retry https://github.com/percona/percona-subunit2junitxml.git
        rm -rf /usr/bin/subunit2junitxml
        ln -s /usr/local/percona-subunit2junitxml/subunit2junitxml /usr/bin/subunit2junitxml
        cd ${CURPLACE}
    fi
    ##get_protobuf
    get_antlr4-runtime
    return;
}

get_tar(){
    TARBALL=$1
    TARFILE=$(basename $(find $WORKDIR/$TARBALL -name 'percona-mysql-shell*.tar.gz' | sort | tail -n1))
    if [ -z $TARFILE ]
    then
        TARFILE=$(basename $(find $CURDIR/$TARBALL -name 'percona-mysql-shell*.tar.gz' | sort | tail -n1))
        if [ -z $TARFILE ]
        then
            echo "There is no $TARBALL for build"
            exit 1
        else
            cp $CURDIR/$TARBALL/$TARFILE $WORKDIR/$TARFILE
        fi
    else
        cp $WORKDIR/$TARBALL/$TARFILE $WORKDIR/$TARFILE
    fi
    return
}

get_deb_sources(){
    param=$1
    echo $param
    FILE=$(basename $(find $WORKDIR/source_deb -name "percona-mysql-shell*.$param" | sort | tail -n1))
    if [ -z $FILE ]
    then
        FILE=$(basename $(find $CURDIR/source_deb -name "percona-mysql-shell*.$param" | sort | tail -n1))
        if [ -z $FILE ]
        then
            echo "There is no sources for build"
            exit 1
        else
            cp $CURDIR/source_deb/$FILE $WORKDIR/
        fi
    else
        cp $WORKDIR/source_deb/$FILE $WORKDIR/
    fi
    return
}

build_ssh(){
    cd "${WORKDIR}"
    wget -nv --no-check-certificate https://www.gnupg.org/ftp/gcrypt/libgcrypt/libgcrypt-1.8.9.tar.bz2
    wget -nv --no-check-certificate https://www.gnupg.org/ftp/gcrypt/libgpg-error/libgpg-error-1.45.tar.bz2
    tar -xvf libgcrypt-1.8.9.tar.bz2
    tar -xvf libgpg-error-1.45.tar.bz2
    rm -f libgpg-error-1.45.tar.bz2 libgcrypt-1.8.9.tar.bz2
    cd libgpg-error-1.45
    ./configure
    make
    make install
    cd -
    cd libgcrypt-1.8.9
    ./configure --with-libgpg-error-prefix="/usr/local"
    make
    make install
    cd -
    cd "${WORKDIR}"
    wget -nv --no-check-certificate http://archive.ubuntu.com/ubuntu/pool/main/libs/libssh/libssh_0.9.6.orig.tar.xz
    tar -xvf libssh_0.9.6.orig.tar.xz
    cd libssh-0.9.6/
    mkdir build
    cd build
    cmake --version
    cmake  -Wno-error-implicit-function-declaration -DWITH_GCRYPT=OFF -DWITH_ZLIB=OFF -DCMAKE_INSTALL_PREFIX=/usr -DCMAKE_BUILD_TYPE=Debug ..
    make
    rm -rf /usr/lib64/cmake/libssh
    make install
    ls -la /usr/lib64/cmake/libssh/
    head -12 /usr/lib64/cmake/libssh/libssh-config-version.cmake
    cd ${WORKDIR}
}

build_srpm(){
    MY_PATH=$(echo $PATH)
    if [ $SRPM = 0 ]
    then
        echo "SRC RPM will not be created"
        return;
    fi
    if [ "x$OS" = "xdeb" ]
    then
        echo "It is not possible to build src rpm here"
        exit 1
    fi
    #build_ssh
    if [ $RHEL != 8 ] && [ $RHEL != 2023 ]; then
        source /opt/rh/devtoolset-7/enable
        source /opt/rh/rh-python38/enable
    fi
    cd $WORKDIR
    rm -rf mysql_version_src
    git clone --depth 1 --filter=blob:none --no-checkout --single-branch --branch "$SHELL_BRANCH" "$SHELL_REPO" mysql_version_src
    (
        cd mysql_version_src
        git sparse-checkout init --cone
        git sparse-checkout set MYSQL_VERSION
        git checkout "$SHELL_BRANCH"
    )
    if [ -f mysql_version_src/MYSQL_VERSION ]; then
        cp mysql_version_src/MYSQL_VERSION "$WORKDIR/MYSQL_VERSION"
    fi
    rm -rf mysql_version_src
    if [ -f MYSQL_VERSION ]; then
        source MYSQL_VERSION
        SHELL_BRANCH="${MYSQL_VERSION_MAJOR}.${MYSQL_VERSION_MINOR}.${MYSQL_VERSION_PATCH}"
    fi
    get_tar "source_tarball"
    rm -fr rpmbuild
    ls | grep -v percona-mysql-shell-*.tar.* | grep -v protobuf | xargs rm -rf
    mkdir -vp rpmbuild/{SOURCES,SPECS,BUILD,SRPMS,RPMS}
    TARFILE=$(basename $(find . -name 'percona-mysql-shell-*.tar.gz' | sort | tail -n1))
    NAME=$(echo ${TARFILE}| awk -F '-' '{print $1"-"$2}')
    VERSION=$(echo ${TARFILE}| awk -F '-' '{print $3}')
    #
    SHORTVER=$(echo ${VERSION} | awk -F '.' '{print $1"."$2}')
    TMPREL=$(echo ${TARFILE}| awk -F '-' '{print $4}')
    RELEASE=${TMPREL%.tar.gz}
    CURRENT_YEAR="$(date +%Y)"
    #
    mkdir -vp rpmbuild/{SOURCES,SPECS,BUILD,SRPMS,RPMS}
    #
    cd ${WORKDIR}/rpmbuild/SPECS
    tar vxzf ${WORKDIR}/${TARFILE} --wildcards '*/packaging/rpm/*.spec.in' --strip=3
    mv mysql-shell.spec.in mysql-shell.spec
    #
    sed -i 's|mysql-shell@PRODUCT_SUFFIX@|percona-mysql-shell@PRODUCT_SUFFIX@|' mysql-shell.spec
    sed -i 's|  mysql-shell|  percona-mysql-shell|' mysql-shell.spec
    sed -i 's|https://cdn.mysql.com/Downloads/%{name}-@MYSH_VERSION@-src.tar.gz|%{name}-@MYSH_VERSION@.tar.gz|' mysql-shell.spec
    sed -i 's|%{name}-@MYSH_VERSION@-src|%{name}-@MYSH_VERSION@|' mysql-shell.spec
    sed -i 's|%setup -q -n %{name}-|%setup -q -n mysql-shell-|' mysql-shell.spec
    #sed -i '/with_protobuf/,/endif/d' mysql-shell.spec
    #sed -i 's|_protobuflibs libprotobuf|_protobuflibs libprotobuf-lite|g' mysql-shell.spec
    sed -i 's/@COMMERCIAL_VER@/0/g' mysql-shell.spec
    sed -i 's/@CLOUD_VER@/0/g' mysql-shell.spec
    sed -i 's/@PRODUCT_SUFFIX@//g' mysql-shell.spec
    sed -i "s/@MYSH_NO_DASH_VERSION@/${SHELL_BRANCH}/g" mysql-shell.spec
    sed -i "s:@RPM_RELEASE@:${RPM_RELEASE}:g" mysql-shell.spec
    sed -i 's/@LICENSE_TYPE@/GPLv2/g' mysql-shell.spec
    sed -i 's/@PRODUCT@/MySQL Shell/' mysql-shell.spec
    sed -i "s/@MYSH_VERSION@/${SHELL_BRANCH}/g" mysql-shell.spec
    sed -i 's:1%{?dist}:1%{?dist}:g'  mysql-shell.spec
    sed -i "s:-DHAVE_PYTHON=1:-DHAVE_PYTHON=2 -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF -DCMAKE_EXE_LINKER_FLAGS=\"-Wl,--as-needed -Wno-error=maybe-uninitialized -Wno-maybe-uninitialized\" -DCMAKE_SHARED_LINKER_FLAGS=\"-Wl,--as-needed -Wno-error=maybe-uninitialized -Wno-maybe-uninitialized\" -DCMAKE_MODULE_LINKER_FLAGS=\"-Wl,--as-needed -Wno-error=maybe-uninitialized -Wno-maybe-uninitialized\" -DCMAKE_CXX_FLAGS_INIT=\"-Wno-error=stringop-overflow -Wno-error=maybe-uninitialized -Wno-odr\" -DPACKAGE_YEAR=${CURRENT_YEAR} -DWITH_PROTOBUF_LITE=ON -DWITH_STATIC_LINKING=ON -DMYSQL_EXTRA_LIBRARIES='-lz -ldl -lssl -lcrypto -licui18n -licuuc -licudata' -DUSE_LD_GOLD=0 :" mysql-shell.spec
    sed -i 's|-DWITH_PROTOBUF=[^ ]*||g' mysql-shell.spec
    sed -i "s|BuildRequires:  python-devel|%if 0%{?rhel} > 7 \|\|  0%{?amzn} >= 2023\nBuildRequires:  python2-devel\n%else\nBuildRequires:  python-devel\n%endif|" mysql-shell.spec
    sed -i '/^# Dependencies for the cloud version/i Requires:       libicu mysql-shell.spec'
    sed -i 's:>= 0.9.2::' mysql-shell.spec
    sed -i 's:libssh-devel:gcc:' mysql-shell.spec
    sed -i "s:prompt/::" mysql-shell.spec
    sed -i 's:%files:for file in $(ls -Ap %{buildroot}/usr/lib/mysqlsh/ | grep -v / | grep -v libpython | grep -v libantlr4-runtime | grep -v libfido | grep -v protobuf | grep -v absl); do rm %{buildroot}/usr/lib/mysqlsh/$file; done\nif [[ -f "/opt/antlr4/usr/local/lib64/libantlr4-runtime.so" ]]; then cp /opt/antlr4/usr/local/lib64/libantlr4-runtime.s* %{buildroot}/usr/lib/mysqlsh/; fi\nif [[ -f "/tmp/polyglot-nativeapi-native-library/libjitexecutor.so" ]]; then cp /tmp/polyglot-nativeapi-native-library/libjitexecutor.so %{buildroot}/usr/lib/mysqlsh/; fi\n%files:' mysql-shell.spec
    #sed -i 's:%files:if [[ -f "/usr/local/lib64/libprotobuf-lite.so" ]]; then cp /usr/local/lib64/libprotobuf* %{buildroot}/usr/lib/mysqlsh/; cp -a /usr/local/lib64/libabsl_* %{buildroot}/usr/lib/mysqlsh/; cp /usr/local/lib64/libgmock* %{buildroot}/usr/lib/mysqlsh/; fi\n%files\n%{_prefix}/lib/mysqlsh/libprotobuf*\n%{_prefix}/lib/mysqlsh/libabsl_*\n%{_prefix}/lib/mysqlsh/libgmock*:' mysql-shell.spec
    if [ ${SHELL_BRANCH:2:1} != 0 ]; then
        sed -i 's:%files:%files\n%{_prefix}/lib/mysqlsh/libprotobuf*\n%{_prefix}/lib/mysqlsh/libabsl_*:' mysql-shell.spec
    fi
    #sed -i 's:%global __requires_exclude ^(:%global _protobuflibs libprotobuf-lite.*|libabsl_.*|libgmock.*\n%global __requires_exclude ^(%{_protobuflibs}|:' mysql-shell.spec
    sed -i "s|%files|%if 0%{?rhel} > 7 \|\| 0%{?amzn} >= 2023\n sed -i 's:/usr/bin/env python$:/usr/bin/env python3:' %{buildroot}/usr/lib/mysqlsh/lib/python3.*/lib2to3/tests/data/*.py\n sed -i 's:/usr/bin/env python$:/usr/bin/env python3:' %{buildroot}/usr/lib/mysqlsh/lib/python3.*/encodings/rot_13.py\n%endif\n\n%files|" mysql-shell.spec
    sed -i "s:%undefine _missing_build_ids_terminate_build:%define _build_id_links none\n%undefine _missing_build_ids_terminate_build:" mysql-shell.spec
    # The bundled Python is copied without its timestamps, so its .pyc caches never
    # match their sources and Python ignores them. Ship the sources only.
    sed -i 's:^%files$:find %{buildroot}%{_prefix}/lib/mysqlsh -type d -name __pycache__ -prune -exec rm -rf {} +\n\n%files:' mysql-shell.spec
    #sed -i 's:%{?_smp_mflags}:VERBOSE=1:g' mysql-shell.spec # if a one thread is required 

    mv mysql-shell.spec percona-mysql-shell.spec
    cat percona-mysql-shell.spec
    cd ${WORKDIR}
    #
    mv -fv ${TARFILE} ${WORKDIR}/rpmbuild/SOURCES
    #
        rpmbuild -bs --define "_topdir ${WORKDIR}/rpmbuild" --define "dist .generic" rpmbuild/SPECS/percona-mysql-shell.spec
    #
    mkdir -p ${WORKDIR}/srpm
    mkdir -p ${CURDIR}/srpm
    cp rpmbuild/SRPMS/*.src.rpm ${CURDIR}/srpm
    cp rpmbuild/SRPMS/*.src.rpm ${WORKDIR}/srpm
    export PATH=$MY_PATH
    return
}

build_rpm(){
    MY_PATH=$(echo $PATH)
    if [ $RPM = 0 ]
    then
        echo "RPM will not be created"
        return;
    fi
    if [ "x$OS" = "xdeb" ]
    then
        echo "It is not possible to build rpm here"
    fi
    #build_ssh
    SRC_RPM=$(basename $(find $WORKDIR/srpm -name 'percona-mysql-shell-*.src.rpm' | sort | tail -n1))
    if [ -z $SRC_RPM ]
    then
        SRC_RPM=$(basename $(find $CURDIR/srpm -name 'percona-mysql-shell-*.src.rpm' | sort | tail -n1))
        if [ -z $SRC_RPM ]
        then
            echo "There is no src rpm for build"
            echo "You can create it using key --build_src_rpm=1"
        else
            cp $CURDIR/srpm/$SRC_RPM $WORKDIR
        fi
    else
        cp $WORKDIR/srpm/$SRC_RPM $WORKDIR
    fi
    cd $WORKDIR
    rm -fr rpmbuild
    mkdir -vp rpmbuild/{SOURCES,SPECS,BUILD,SRPMS,RPMS}
    cp $SRC_RPM rpmbuild/SRPMS/
    ARCH=$(echo $(uname -m) | sed -e 's:i686:i386:g')
    #
    echo "RHEL=${RHEL}" >> mysql-shell.properties
    echo "ARCH=${ARCH}" >> mysql-shell.properties
    #
    SRCRPM=$(basename $(find . -name '*.src.rpm' | sort | tail -n1))
    mkdir -vp rpmbuild/{SOURCES,SPECS,BUILD,SRPMS,RPMS}
    #
    mv *.src.rpm rpmbuild/SRPMS
    if [ $RHEL != 8 ] && [ $RHEL != 2023 ]; then
        source /opt/rh/devtoolset-7/enable
        source /opt/rh/rh-python38/enable
    fi
    #get_v8
    get_GraalVM
    ##get_protobuf
    get_database
    build_oci_sdk
    if [ $RHEL = 7 ]; then
        source /opt/rh/devtoolset-7/enable
        source /opt/rh/rh-python38/enable
    elif [ $RHEL = 6 ]; then
        source /opt/rh/devtoolset-7/enable
    elif [ $RHEL = 9 ]; then
        yum -y install gcc-toolset-13-gcc gcc-toolset-13-gcc-c++ gcc-toolset-13-binutils gcc-toolset-13-annobin-annocheck gcc-toolset-13-annobin-plugin-gcc
        update-alternatives --install /usr/bin/cc cc /opt/rh/gcc-toolset-13/root/bin/cc 90
        update-alternatives --install /usr/bin/gcc gcc /opt/rh/gcc-toolset-13/root/bin/gcc 90
        update-alternatives --install /usr/bin/c++ c++ /opt/rh/gcc-toolset-13/root/bin/c++ 90
        update-alternatives --install /usr/bin/g++ g++ /opt/rh/gcc-toolset-13/root/bin/g++ 90
    fi
    get_antlr4-runtime
    find / \
     -name 'libprotobuf*' -type f -printf '%p\t%s bytes\t%TY-%Tm-%Td %TH:%TM\n'
    cd ${WORKDIR}
    #
    if [ ${RHEL} = 6 ]; then
        rpmbuild --define "_topdir ${WORKDIR}/rpmbuild" --define "dist .el${RHEL}" --define "with_mysql_source $WORKDIR/percona-server" --define "static 1" --define "with_protobuf $WORKDIR/protobuf/src/" --define "with_oci $WORKDIR/oci_sdk" --define "bundled_openssl /usr/local/openssl" --define "bundled_python /usr/local/python37/" --define "bundled_shared_python yes" --define "jit_executor_lib $WORKDIR/polyglot-nativeapi-native-library/" --rebuild rpmbuild/SRPMS/${SRCRPM}
    elif [ ${RHEL} = 7 ]; then
        source /opt/rh/devtoolset-11/enable
        rpmbuild --define "_topdir ${WORKDIR}/rpmbuild" --define "dist .el${RHEL}" --define "with_mysql_source $WORKDIR/percona-server" --define "static 1" --define "with_protobuf $WORKDIR/protobuf/src/" --define "with_oci $WORKDIR/oci_sdk" --define "bundled_python /usr/local/python311/" --define "bundled_shared_python yes" --define "bundled_antlr /opt/antlr4/usr/local/" --define "jit_executor_lib $WORKDIR/polyglot-nativeapi-native-library/" --rebuild rpmbuild/SRPMS/${SRCRPM}
    elif [ ${RHEL} = 8 ]; then
        if [ ${SHELL_BRANCH:2:1} = 1 ]; then
            source /opt/rh/gcc-toolset-11/enable
        else
            source /opt/rh/gcc-toolset-12/enable
        fi
        rpmbuild --define "_topdir ${WORKDIR}/rpmbuild" --define "dist .el${RHEL}" --define "with_mysql_source $WORKDIR/percona-server" --define "static 1" --define "with_protobuf $WORKDIR/protobuf/src/" --define "with_oci $WORKDIR/oci_sdk" --define "bundled_python /usr/local/python311/" --define "bundled_shared_python yes" --define "bundled_antlr /opt/antlr4/usr/local/" --define "jit_executor_lib $WORKDIR/polyglot-nativeapi-native-library/" --rebuild rpmbuild/SRPMS/${SRCRPM}
    else
        QA_RPATHS=$((0x0001|0x0002|0x0010)) rpmbuild --define "_topdir ${WORKDIR}/rpmbuild" --define "dist .${OS_NAME}" --define "with_mysql_source $WORKDIR/percona-server" --define "static 1" --define "with_protobuf $WORKDIR/protobuf/src/" --define "with_oci $WORKDIR/oci_sdk" --define "bundled_python /usr/local/python311/" --define "bundled_shared_python yes" --define "bundled_antlr /opt/antlr4/usr/local/" --define "jit_executor_lib $WORKDIR/polyglot-nativeapi-native-library/" --rebuild rpmbuild/SRPMS/${SRCRPM}
    fi
    return_code=$?
    if [ $return_code != 0 ]; then
        exit $return_code
    fi
    mkdir -p ${WORKDIR}/rpm
    mkdir -p ${CURDIR}/rpm
    cp rpmbuild/RPMS/*/*.rpm ${WORKDIR}/rpm
    cp rpmbuild/RPMS/*/*.rpm ${CURDIR}/rpm
    export PATH=$MY_PATH
}

build_source_deb(){
    if [ $SDEB = 0 ]
    then
        echo "source deb package will not be created"
        return;
    fi
    if [ "x$OS" = "xrpm" ]
    then
        echo "It is not possible to build source deb here"
        exit 1
    fi
    #build_ssh
    apt -y install libprotobuf-dev protobuf-compiler
    rm -rf mysql-shell*
    get_tar "source_tarball"
    rm -f *.dsc *.orig.tar.gz *.debian.tar.* *.changes
    #
    TARFILE=$(basename $(find . -name 'percona-mysql-shell-*.tar.gz' | grep -v tokudb | sort | tail -n1))
    NAME=$(echo ${TARFILE}| awk -F '-' '{print $1"-"$2"-"$3}')
    VERSION=$(echo ${TARFILE}| awk -F '-' '{print $4}' | awk -F '.tar' '{print $1}')
    SHORTVER=$(echo ${VERSION} | awk -F '.' '{print $1"."$2}')
    TMPREL="1.tar.gz"
    RELEASE=1
    NEWTAR=${NAME}_${VERSION}-${RELEASE}.orig.tar.gz
    mv ${TARFILE} ${NEWTAR}
    tar xzf ${NEWTAR}
    cd mysql-shell-${VERSION}
    sed -i 's:native:quilt:g' debian/source/format
    sed -i 's|Source: mysql-shell|Source: percona-mysql-shell|' debian/control
    sed -i 's|Package: mysql-shell|Package: percona-mysql-shell|' debian/control
    sed -i 's|cmake (>= 2.8.5), ||' debian/control
    sed -i 's|cmake, ||' debian/control
    sed -i 's|mysql-shell|percona-mysql-shell|' debian/changelog
    sed -i 's|${misc:Depends},|${misc:Depends}, python3|' debian/control
    sed -i 's|(>=0.9.2)||' debian/control
    sed -i 's|libssh-dev ,||' debian/control
    sed -i '17d' debian/control
    echo 'usr/lib/mysqlsh/libjitexecutor.so' >> debian/mysql-shell.install
    dch -D unstable --force-distribution -v "${VERSION}-${RELEASE}-${DEB_RELEASE}" "Update to new upstream release ${VERSION}-${RELEASE}-1"
    dpkg-buildpackage -S
    cd ${WORKDIR}
    mkdir -p $WORKDIR/source_deb
    mkdir -p $CURDIR/source_deb
    cp percona*.tar.* $WORKDIR/source_deb
    cp percona*_source.changes $WORKDIR/source_deb
    cp percona*.dsc $WORKDIR/source_deb
    cp percona*.orig.tar.gz $WORKDIR/source_deb
    cp percona*.tar.* $CURDIR/source_deb
    cp percona*_source.changes $CURDIR/source_deb
    cp percona*.dsc $CURDIR/source_deb
    cp percona*.orig.tar.gz $CURDIR/source_deb
}

build_deb(){
    if [ $DEB = 0 ]
    then
        echo "Deb package will not be created"
        return;
    fi
    if [ "x$OS" = "xrpm" ]
    then
        echo "It is not possible to build source deb here"
        exit 1
    fi
    #build_ssh
    for file in 'dsc' 'orig.tar.gz' 'changes' 'tar.xz'
    do
        get_deb_sources $file
    done
    cd $WORKDIR
    rm -fv *.deb *.ddeb
    export DEBIAN_VERSION="$(lsb_release -sc)"
    export CURRENT_YEAR="$(date +%Y)"
    DSC=$(basename $(find . -name '*.dsc' | sort | tail -n 1))
    DIRNAME=$(echo ${DSC%-${DEB_RELEASE}.dsc} | sed -e 's:_:-:g')
    VERSION=$(echo ${DSC} | sed -e 's:_:-:g' | awk -F'-' '{print $4}')
    RELEASE=$(echo ${DSC} | sed -e 's:_:-:g' | awk -F'-' '{print $5}')
    ARCH=$(uname -m)
    export EXTRAVER=${MYSQL_VERSION_EXTRA#-}
    #
    echo "ARCH=${ARCH}" >> mysql-shell.properties
    echo "DEBIAN_VERSION=${DEBIAN_VERSION}" >> mysql-shell.properties
    echo "VERSION=${VERSION}" >> mysql-shell.properties
    #
    dpkg-source -x ${DSC}
    ##get_protobuf
    get_database
    #get_v8
    get_GraalVM
    build_oci_sdk
    cd ${WORKDIR}/percona-mysql-shell-${SHELL_BRANCH}-1
    sed -i 's:3.8:3.6:' CMakeLists.txt
    sed -i 's/make -j8/make -j8\n\t/' debian/rules
    sed -i '/-DCMAKE/,/j8/d' debian/rules
    sed -i 's/--fail-missing//' debian/rules
    cp debian/mysql-shell.install debian/install
    if [ ${SHELL_BRANCH:2:1} != 0 ]; then
        echo "usr/lib/mysqlsh/libprotobuf-lite.so*" >> debian/install
        echo "usr/lib/mysqlsh/libabsl_*.so*" >> debian/install
    fi
    sed -i 's:-rm -fr debian/tmp/usr/lib*/*.{so*,a} 2>/dev/null:-rm -fr debian/tmp/usr/lib*/*.{so*,a} 2>/dev/null\n\tmv debian/tmp/usr/local/* debian/tmp/usr/\n\trm -rf debian/tmp/usr/local:' debian/rules
    sed -i 's|-DWITH_PROTOBUF=[^ ]*||g' debian/rules
    if [ "x${DEBIAN_VERSION}" = "xjammy" -o "x${DEBIAN_VERSION}" = "xnoble" ]; then
        sed -i "s:VERBOSE=1:-DUSE_LD_GOLD=ON -DCMAKE_SHARED_LINKER_FLAGS="-Wl,--gc-sections" -DCMAKE_MODULE_LINKER_FLAGS="-Wl,--gc-sections" -DCMAKE_CXX_FLAGS=\"-Wno-stringop-overflow -Wno-maybe-uninitialized\" -DCMAKE_C_FLAGS="" -DCMAKE_EXE_LINKER_FLAGS="-Wl,--as-needed" -DBUNDLED_PYTHON_DIR=\"/usr/local/python312\" -DPYTHON_INCLUDE_DIRS=\"/usr/local/python312/include/python3.12\" -DPYTHON_LIBRARIES=\"/usr/local/python312/lib/libpython3.12.so\" -DBUNDLED_ANTLR_DIR=\"/opt/antlr4/usr/local\" -DPACKAGE_YEAR=${CURRENT_YEAR} -DCMAKE_BUILD_TYPE=Release -DEXTRA_INSTALL=\"\" -DEXTRA_NAME_SUFFIX=\"\" -DMYSQL_SOURCE_DIR=${WORKDIR}/percona-server -DMYSQL_BUILD_DIR=${WORKDIR}/percona-server/bld -DMYSQL_EXTRA_LIBRARIES=\"-lz -ldl -lssl -lcrypto -licui18n -licuuc -licudata \" -DWITH_PROTOBUF_LITE=ON -DJIT_EXECUTOR_LIB=${WORKDIR}/polyglot-nativeapi-native-library -DHAVE_PYTHON=1 -DWITH_STATIC_LINKING=ON -DZLIB_LIBRARY=${WORKDIR}/percona-server/extra/zlib -DWITH_OCI=$WORKDIR/oci_sdk -DBUNDLED_ABSEIL_LIBRARIES=${WORKDIR}/percona-server/bld/library_output_directory . \n\t DEB_BUILD_HARDENING=1 make -j1 VERBOSE=1:" debian/rules
        sed -i "s/override_dh_auto_clean:/override_dh_auto_clean:\n\noverride_dh_auto_build:\n\tmake -j1/" debian/rules
    elif -o [ "x${DEBIAN_VERSION}" = "xresolute" ]; then
        sed -i "s:VERBOSE=1:-DCMAKE_SHARED_LINKER_FLAGS="-Wl,--copy-dt-needed-entries" -DCMAKE_MODULE_LINKER_FLAGS="-Wl,--copy-dt-needed-entries" -DCMAKE_CXX_FLAGS=\"-Wno-stringop-overflow -Wno-maybe-uninitialized\" -DCMAKE_C_FLAGS="" -DCMAKE_EXE_LINKER_FLAGS="-Wl,--as-needed,--copy-dt-needed-entries" -DBUNDLED_PYTHON_DIR=\"/usr/local/python312\" -DPYTHON_INCLUDE_DIRS=\"/usr/local/python312/include/python3.12\" -DPYTHON_LIBRARIES=\"/usr/local/python312/lib/libpython3.12.so\" -DBUNDLED_ANTLR_DIR=\"/opt/antlr4/usr/local\" -DPACKAGE_YEAR=${CURRENT_YEAR} -DCMAKE_BUILD_TYPE=Release -DEXTRA_INSTALL=\"\" -DEXTRA_NAME_SUFFIX=\"\" -DMYSQL_SOURCE_DIR=${WORKDIR}/percona-server -DMYSQL_BUILD_DIR=${WORKDIR}/percona-server/bld -DMYSQL_EXTRA_LIBRARIES=\"-lz -ldl -lssl -lcrypto -licui18n -licuuc -licudata \" -DWITH_PROTOBUF_LITE=ON -DJIT_EXECUTOR_LIB=${WORKDIR}/polyglot-nativeapi-native-library -DHAVE_PYTHON=1 -DWITH_STATIC_LINKING=ON -DZLIB_LIBRARY=${WORKDIR}/percona-server/extra/zlib -DWITH_OCI=$WORKDIR/oci_sdk -DBUNDLED_ABSEIL_LIBRARIES=${WORKDIR}/percona-server/bld/library_output_directory . \n\t DEB_BUILD_HARDENING=1 make -j1 VERBOSE=1:" debian/rules
    else
        sed -i "s:VERBOSE=1:-DBUNDLED_PYTHON_DIR=\"/usr/local/python312\" -DPYTHON_INCLUDE_DIRS=\"/usr/local/python312/include/python3.12\" -DPYTHON_LIBRARIES=\"/usr/local/python312/lib/libpython3.12.so\" -DBUNDLED_ANTLR_DIR=\"/opt/antlr4/usr/local\" -DPACKAGE_YEAR=${CURRENT_YEAR} -DCMAKE_BUILD_TYPE=RelWithDebInfo -DEXTRA_INSTALL=\"\" -DEXTRA_NAME_SUFFIX=\"\" -DMYSQL_SOURCE_DIR=${WORKDIR}/percona-server -DMYSQL_BUILD_DIR=${WORKDIR}/percona-server/bld -DMYSQL_EXTRA_LIBRARIES=\"-lz -ldl -lssl -lcrypto -licui18n -licuuc -licudata \" -DWITH_PROTOBUF_LITE=ON -DJIT_EXECUTOR_LIB=${WORKDIR}/polyglot-nativeapi-native-library -DHAVE_PYTHON=1 -DWITH_STATIC_LINKING=ON -DZLIB_LIBRARY=${WORKDIR}/percona-server/extra/zlib -DWITH_OCI=$WORKDIR/oci_sdk . \n\t DEB_BUILD_HARDENING=1 make -j8 VERBOSE=1:" debian/rules
    fi
    if [ "x$OS_NAME" != "xbuster" ]; then
        sed -i 's:} 2>/dev/null:} 2>/dev/null\n\tmv debian/tmp/usr/local/* debian/tmp/usr/\n\tcp debian/../bin/* debian/tmp/usr/bin/\n\trm -fr debian/tmp/usr/local:' debian/rules
    else
        sed -i 's:} 2>/dev/null:} 2>/dev/null\n\tmv debian/tmp/usr/local/* debian/tmp/usr/\n\trm -fr debian/tmp/usr/local\n\trm -fr debian/tmp/usr/bin/mysqlshrec:' debian/rules
    fi
    sed -i 's|override_dh_auto_clean:|override_dh_builddeb:\n\tdh_builddeb -- -Zgzip\n\noverride_dh_auto_clean:|' debian/rules
    #sed -i 's|override_dh_install:|\tcp -v /usr/local/lib/libprotobuf-lite* debian/tmp/usr/lib/mysqlsh\n\tcp -a -v /usr/local/lib/libabsl_* debian/tmp/usr/lib/mysqlsh\n\tcp -v /usr/local/lib/libgmock* debian/tmp/usr/lib/mysqlsh\n\noverride_dh_install:|' debian/rules
    sed -i 's@^\tdh_install $@&\n\t# Ensure private libs can find each other at runtime\n\tfor lib in debian/percona-mysql-shell$(PRODUCT_SUFFIX)/usr/lib/mysqlsh/lib*.so*; do \\\n\t  [ -f "$$lib" ] \&\& [ ! -L "$$lib" ] \&\& ! readelf -d "$$lib" 2>/dev/null | grep -qE '"'"'R(UN)?PATH'"'"' \&\& patchelf --debug --set-rpath '"'"'$$ORIGIN'"'"' "$$lib" || true; \\\n\tdone@' debian/rules
    #sed -i 's|override_dh_install:|\tcp -a -v /usr/local/lib/libgmock* debian/tmp/usr/lib/mysqlsh\n\noverride_dh_install:|' debian/rules
    #sed -i 's|override_dh_install:|\tcp -a -v /opt/antlr4/usr/local/lib/libg* debian/tmp/usr/lib/mysqlsh\n\noverride_dh_install:|' debian/rules
    sed -i 's@^\tdh_install $@\tfind debian/tmp -type d -name __pycache__ -prune -exec rm -rf {} +\n&@' debian/rules
    sed -i 's:, libprotobuf-dev, protobuf-compiler::' debian/control
    grep -r "Werror" * | awk -F ':' '{print $1}' | sort | uniq | xargs sed -i 's/-Werror/-Wno-error/g'
    dch -b -m -D "$DEBIAN_VERSION" --force-distribution -v "${VERSION}-${RELEASE}-${DEB_RELEASE}.${DEBIAN_VERSION}" 'Update distribution'
    dpkg-buildpackage -rfakeroot -uc -us -b
    cd ${WORKDIR}
    # Ubuntu's debhelper hard-codes the .ddeb extension for automatic dbgsym
    # packages; rename them to .deb so they are collected and published like
    # on Debian (the payload is a regular deb archive).
    for ddeb in $WORKDIR/*.ddeb; do
        [ -e "${ddeb}" ] || continue
        mv -v "${ddeb}" "${ddeb%.ddeb}.deb"
    done
    mkdir -p $CURDIR/deb
    mkdir -p $WORKDIR/deb
    cp $WORKDIR/*.deb $WORKDIR/deb
    cp $WORKDIR/*.deb $CURDIR/deb
}

build_tarball(){
    if [ $TARBALL = 0 ]
    then
        echo "Binary tarball will not be created"
        return;
    fi
    get_tar "source_tarball"
    cd $WORKDIR
    TARFILE=$(basename $(find . -name 'percona-mysql-shell*.tar.gz' | sort | tail -n1))
    if [ -f /etc/debian_version ]; then
        export OS_RELEASE="$(lsb_release -sc)"
    fi
    #
    if [ -f /etc/redhat-release ]; then
        export OS_RELEASE="centos$(lsb_release -sr | awk -F'.' '{print $1}')"
        RHEL=$(rpm --eval %rhel)
        if [ $RHEL != 8 ]; then
            source /opt/rh/devtoolset-7/enable
            source /opt/rh/rh-python36/enable
        fi
    fi
    #
    ARCH=$(uname -m 2>/dev/null||true)
    TARFILE=$(basename $(find . -name 'percona-mysql-shell*.tar.gz' | sort | grep -v "tools" | tail -n1))
    NAME=$(echo ${TARFILE}| awk -F '-' '{print $1"-"$2"-"$3}')
    VERSION=$(echo ${TARFILE}| awk -F '-' '{print $4}' | awk -F '.tar' '{print $1}')
    VER=$(echo ${TARFILE}| awk -F '-' '{print $4}' | awk -F'.' '{print $1}')
    #
    SHORTVER=$(echo ${VERSION} | awk -F '.' '{print $1"."$2}')
    TMPREL=$(echo ${TARFILE}| awk -F '-' '{print $5}')
    RELEASE=${TMPREL%.tar.gz}
    #
    get_database
    #get_v8
    get_GraalVM
    #build_ssh
    build_oci_sdk
    cd ${WORKDIR}
    rm -fr ${TARFILE%.tar.gz}
    tar xzf ${TARFILE}
    cd mysql-shell-${VERSION}
    DIRNAME="tarball"
    mkdir bld
    cd bld
    if [ "${ARCH}" = "x86_64" ]; then
        EXTRA_CXX_FLAGS="-march=x86-64-v2 -mtune=generic"
    elif [ "${ARCH}" = "aarch64" ]; then
        EXTRA_CXX_FLAGS="-march=armv8-a+crc -mtune=generic -moutline-atomics"
    fi
    if [ -f /etc/redhat-release ]; then
        if [ $RHEL = 7 ]; then
            source /opt/rh/devtoolset-11/enable
        fi
        if [ $RHEL = 8 ]; then
            if [ ${SHELL_BRANCH:2:1} = 1 ]; then
                source /opt/rh/gcc-toolset-11/enable
            else
                source /opt/rh/gcc-toolset-12/enable
            fi
        fi
        if [ $RHEL = 9 -o $RHEL = 10 ]; then
            source /opt/rh/gcc-toolset-12/enable
            cmake .. -DMYSQL_SOURCE_DIR=${WORKDIR}/percona-server \
                -DCMAKE_BUILD_TYPE=RelWithDebInfo \
                -DCMAKE_CXX_FLAGS_INIT="-O2 ${EXTRA_CXX_FLAGS}" \
                -DMYSQL_BUILD_DIR=${WORKDIR}/percona-server/bld \
                -DMYSQL_EXTRA_LIBRARIES="-lz -ldl -lssl -lcrypto -licui18n -licuuc -licudata " \
                -DJIT_EXECUTOR_LIB=${WORKDIR}/polyglot-nativeapi-native-library \
                -DHAVE_PYTHON=1 \
                -DWITH_OCI=$WORKDIR/oci_sdk \
                -DWITH_STATIC_LINKING=ON \
                -DWITH_PROTOBUF_LITE=ON \
                -DZLIB_LIBRARY=${WORKDIR}/percona-server/extra/zlib \
                -DBUNDLED_OPENSSL_DIR=system \
                -DBUNDLED_SSH_DIR='' \
                -DBUNDLED_ANTLR_DIR=/opt/antlr4/usr/local \
                -DBUNDLED_PYTHON_DIR=/usr/local/python311 \
                -DPYTHON_INCLUDE_DIRS=/usr/local/python311/include/python3.11 \
                -DPYTHON_LIBRARIES=/usr/local/python311/lib/libpython3.11.so \
                -DJIT_EXECUTOR_LIB=${WORKDIR}/polyglot-nativeapi-native-library
        elif [ $RHEL = 7 -o $RHEL = 8 ]; then
            cmake .. -DMYSQL_SOURCE_DIR=${WORKDIR}/percona-server \
                -DMYSQL_BUILD_DIR=${WORKDIR}/percona-server/bld \
                -DMYSQL_EXTRA_LIBRARIES="-lz -ldl -lssl -lcrypto -licui18n -licuuc -licudata " \
                -DJIT_EXECUTOR_LIB=${WORKDIR}/polyglot-nativeapi-native-library \
                -DHAVE_PYTHON=1 \
                -DWITH_OCI=$WORKDIR/oci_sdk \
                -DWITH_STATIC_LINKING=ON \
                -DWITH_PROTOBUF_LITE=ON \
                -DPYTHON_INCLUDE_DIRS=/usr/local/python311/include/python3.11 \
                -DPYTHON_LIBRARIES=/usr/local/python311/lib/libpython3.11.so \
                -DBUNDLED_SHARED_PYTHON=yes \
                -DZLIB_LIBRARY=${WORKDIR}/percona-server/extra/zlib \
                -DBUNDLED_PYTHON_DIR=/usr/local/python311 \
                -DBUNDLED_ANTLR_DIR=/opt/antlr4/usr/local \
                -DJIT_EXECUTOR_LIB=${WORKDIR}/polyglot-nativeapi-native-library
        else
            cmake .. -DMYSQL_SOURCE_DIR=${WORKDIR}/percona-server \
                -DCMAKE_BUILD_TYPE=RelWithDebInfo \
                -DCMAKE_CXX_FLAGS_INIT="-O2 ${EXTRA_CXX_FLAGS}" \
                -DMYSQL_BUILD_DIR=${WORKDIR}/percona-server/bld \
                -DMYSQL_EXTRA_LIBRARIES="-lz -ldl -lssl -lcrypto -licui18n -licuuc -licudata " \
                -DJIT_EXECUTOR_LIB=${WORKDIR}/polyglot-nativeapi-native-library \
                -DHAVE_PYTHON=2 \
                -DWITH_OCI=$WORKDIR/oci_sdk \
                -DWITH_STATIC_LINKING=ON \
                -DZLIB_LIBRARY=${WORKDIR}/percona-server/extra/zlib \
                -DWITH_PROTOBUF_LITE=ON \
                -DBUNDLED_OPENSSL_DIR=/usr/local/openssl11 \
                -DPYTHON_INCLUDE_DIRS=/usr/local/python311/include/python3.11 \
                -DPYTHON_LIBRARIES=/usr/local/python311/lib/libpython3.11.so \
                -DBUNDLED_SHARED_PYTHON=yes \
                -DBUNDLED_PYTHON_DIR=/usr/local/python311 \
                -DBUNDLED_ANTLR_DIR=/opt/antlr4/usr/local \
                -DJIT_EXECUTOR_LIB=${WORKDIR}/polyglot-nativeapi-native-library
        fi
    else
        cmake .. -DMYSQL_SOURCE_DIR=${WORKDIR}/percona-server \
            -DCMAKE_BUILD_TYPE=RelWithDebInfo \
            -DCMAKE_CXX_FLAGS_INIT="-O2 ${EXTRA_CXX_FLAGS}" \
            -DMYSQL_BUILD_DIR=${WORKDIR}/percona-server/bld \
            -DMYSQL_EXTRA_LIBRARIES="-lz -ldl -lssl -lcrypto -licui18n -licuuc -licudata " \
            -DJIT_EXECUTOR_LIB=${WORKDIR}/polyglot-nativeapi-native-library \
            -DHAVE_PYTHON=1 \
            -DZLIB_LIBRARY=${WORKDIR}/percona-server/extra/zlib \
            -DWITH_PROTOBUF_LITE=ON \
            -DWITH_OCI=$WORKDIR/oci_sdk \
            -DWITH_STATIC_LINKING=ON \
            -DBUNDLED_ANTLR_DIR=/opt/antlr4/usr/local \
            -DBUNDLED_PYTHON_DIR=/usr/local/python312 \
            -DJIT_EXECUTOR_LIB=${WORKDIR}/polyglot-nativeapi-native-library \
            -DPYTHON_INCLUDE_DIRS=/usr/local/python312/include/python3.12 \
            -DPYTHON_LIBRARIES=/usr/local/python312/lib/libpython3.12.so
    fi
    make -j4
    strip -v --strip-debug bin/mysqlsh
    mkdir ${NAME}-${VERSION}-linux-${ARCH}-glibc${GLIBC_VERSION}
    cp -r bin ${NAME}-${VERSION}-linux-${ARCH}-glibc${GLIBC_VERSION}/
    cp -r share ${NAME}-${VERSION}-linux-${ARCH}-glibc${GLIBC_VERSION}/
    if [ -d lib ]; then
        cp -r lib ${NAME}-${VERSION}-linux-${ARCH}-glibc${GLIBC_VERSION}/
    fi
    LIB_DIR=$([ -d /usr/local/lib64 ] && echo /usr/local/lib64 || echo /usr/local/lib)
    if [ -f /etc/redhat-release ]; then
        cp -a /usr/lib64/libicu* ${NAME}-${VERSION}-linux-${ARCH}-glibc${GLIBC_VERSION}/lib/mysqlsh/
    fi
    #cp -a ${LIB_DIR}/libprotobuf-lite.so.* ${NAME}-${VERSION}-linux-glibc${GLIBC_VERSION}/lib/mysqlsh/
    #cp -a ${LIB_DIR}/libabsl_* ${NAME}-${VERSION}-linux-glibc${GLIBC_VERSION}/lib/mysqlsh/
    chmod +x ${NAME}-${VERSION}-linux-${ARCH}-glibc${GLIBC_VERSION}/lib/mysqlsh/*.so*
    cd ${NAME}-${VERSION}-linux-${ARCH}-glibc${GLIBC_VERSION}
    patchelf --debug --set-rpath '$ORIGIN' lib/mysqlsh/libabsl_*
    ln -s bin libexec
    cd ..
    find ${NAME}-${VERSION}-linux-${ARCH}-glibc${GLIBC_VERSION} -type d -name __pycache__ -prune -exec rm -rf {} +
    tar -zcvf ${NAME}-${VERSION}-linux-${ARCH}-glibc${GLIBC_VERSION}.tar.gz ${NAME}-${VERSION}-linux-${ARCH}-glibc${GLIBC_VERSION}
    mkdir -p ${WORKDIR}/${DIRNAME}
    mkdir -p ${CURDIR}/${DIRNAME}
    cp *.tar.gz ${WORKDIR}/${DIRNAME}
    cp *.tar.gz ${CURDIR}/${DIRNAME}
}
#main
CURDIR=$(pwd)
VERSION_FILE=$CURDIR/mysql-shell.properties
args=
WORKDIR=
SRPM=0
SDEB=0
RPM=0
DEB=0
SOURCE=0
TARBALL=0
OS_NAME=
ARCH=
OS=
PROTOBUF_REPO="https://github.com/protocolbuffers/protobuf.git"
SHELL_REPO="https://github.com/mysql/mysql-shell.git"
SHELL_BRANCH="8.0.31"
PROTOBUF_BRANCH=v4.24.4
INSTALL=0
REVISION=0
BRANCH="release-8.0.31-23"
RPM_RELEASE=1
DEB_RELEASE=1
YASSL=0
REPO="https://github.com/percona/percona-server.git"
MYSQL_VERSION_EXTRA=-1
parse_arguments PICK-ARGS-FROM-ARGV "$@"
if [ ${YASSL} = 1 ]; then
    TARBALL=1
fi
check_workdir
get_system
install_deps
get_sources
build_tarball
build_srpm
build_source_deb
build_rpm
build_deb
