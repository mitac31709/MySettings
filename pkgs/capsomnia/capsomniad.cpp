#include "capsomniad.hpp"

int main() {
    capsomnia::CapsomniaDaemon daemon;
    return daemon.run();
}
