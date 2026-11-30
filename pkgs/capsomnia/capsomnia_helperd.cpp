#include "capsomnia_helperd.hpp"

#include <cstdlib>
#include <string>

int main() {
    const char* sock_env = std::getenv("CAPS_HELPER_SOCKET");
    const char* grp_env = std::getenv("CAPS_HELPER_GROUP");
    std::string sock_path = (sock_env && *sock_env) ? sock_env : capsomnia::kDefaultHelperSocketPath;
    std::string sock_group = (grp_env && *grp_env) ? grp_env : "wheel";
    capsomnia::HelperServer server(sock_path, sock_group);
    return server.run();
}
