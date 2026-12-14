CXX ?= g++
PKG_CONFIG ?= pkg-config

BASE_CXXFLAGS := -std=c++20 -O2 -Wall -Wextra -pthread $(CXXFLAGS)
PCH := capsomnia_core.hpp.gch
PCH_FLAGS := -include capsomnia_core.hpp -Winvalid-pch

GIO_CFLAGS := $(shell $(PKG_CONFIG) --cflags gio-2.0 gio-unix-2.0)
GIO_LIBS := $(shell $(PKG_CONFIG) --libs gio-2.0 gio-unix-2.0)
GTK_CFLAGS := $(shell $(PKG_CONFIG) --cflags gtk4)
GTK_LIBS := $(shell $(PKG_CONFIG) --libs gtk4)

BINS := capsomnia-helperd capsomniad cpsm capsomnia-menu capsomnia-settings

.PHONY: all check clean

all: $(BINS)

check: test_capsomnia
	./test_capsomnia

$(PCH): capsomnia_core.hpp
	$(CXX) $(BASE_CXXFLAGS) -x c++-header $< -o $@

capsomnia_core.o: capsomnia_core.cpp capsomnia_core.hpp $(PCH)
	$(CXX) $(BASE_CXXFLAGS) $(PCH_FLAGS) -c $< -o $@

capsomnia_helperd_core.o: capsomnia_helperd_core.cpp capsomnia_helperd.hpp capsomnia_core.hpp $(PCH)
	$(CXX) $(BASE_CXXFLAGS) $(PCH_FLAGS) -c $< -o $@

capsomniad_core.o: capsomniad_core.cpp capsomniad.hpp capsomnia_helperd.hpp capsomnia_core.hpp $(PCH)
	$(CXX) $(BASE_CXXFLAGS) $(PCH_FLAGS) $(GIO_CFLAGS) -c $< -o $@

capsomnia_helperd.o: capsomnia_helperd.cpp capsomnia_helperd.hpp capsomnia_core.hpp $(PCH)
	$(CXX) $(BASE_CXXFLAGS) $(PCH_FLAGS) -c $< -o $@

capsomniad.o: capsomniad.cpp capsomniad.hpp capsomnia_core.hpp $(PCH)
	$(CXX) $(BASE_CXXFLAGS) $(PCH_FLAGS) $(GIO_CFLAGS) -c $< -o $@

cpsm.o: cpsm.cpp capsomnia_core.hpp $(PCH)
	$(CXX) $(BASE_CXXFLAGS) $(PCH_FLAGS) -c $< -o $@

capsomnia_menu.o: capsomnia_menu.cpp capsomnia_core.hpp $(PCH)
	$(CXX) $(BASE_CXXFLAGS) $(PCH_FLAGS) -c $< -o $@

capsomnia_settings.o: capsomnia_settings.cpp capsomnia_core.hpp $(PCH)
	$(CXX) $(BASE_CXXFLAGS) $(PCH_FLAGS) $(GTK_CFLAGS) -c $< -o $@

test_capsomnia.o: test_capsomnia.cpp capsomnia_core.hpp capsomnia_helperd.hpp capsomniad.hpp $(PCH)
	$(CXX) $(BASE_CXXFLAGS) $(PCH_FLAGS) $(GIO_CFLAGS) -c $< -o $@

capsomnia-helperd: capsomnia_helperd.o capsomnia_helperd_core.o capsomnia_core.o
	$(CXX) $(BASE_CXXFLAGS) $^ -o $@

capsomniad: capsomniad.o capsomniad_core.o capsomnia_core.o
	$(CXX) $(BASE_CXXFLAGS) $^ $(GIO_LIBS) -o $@

cpsm: cpsm.o capsomnia_core.o
	$(CXX) $(BASE_CXXFLAGS) $^ -o $@

capsomnia-menu: capsomnia_menu.o capsomnia_core.o
	$(CXX) $(BASE_CXXFLAGS) $^ -o $@

capsomnia-settings: capsomnia_settings.o capsomnia_core.o
	$(CXX) $(BASE_CXXFLAGS) $^ $(GTK_LIBS) -o $@

test_capsomnia: test_capsomnia.o capsomnia_core.o capsomnia_helperd_core.o capsomniad_core.o
	$(CXX) $(BASE_CXXFLAGS) $^ $(GIO_LIBS) -o $@

clean:
	rm -f $(PCH) *.o $(BINS) test_capsomnia
