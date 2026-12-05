// Fixture for the published room-worker ABI using real ReactPhysics3D.
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <reactphysics3d/reactphysics3d.h>

namespace {
using namespace reactphysics3d;
char request[65536];
char snapshot[40];
struct Simulation {
    PhysicsCommon physics;
    PhysicsWorld* world = physics.createPhysicsWorld();
    RigidBody* box = world->createRigidBody(
        Transform(Vector3(0, 3, 0), Quaternion::identity()));

    Simulation() {
        const auto identity = Transform::identity();
        auto* floor = world->createRigidBody(
            Transform(Vector3(0, -0.5f, 0), Quaternion::identity()));
        floor->setType(BodyType::STATIC);
        floor->addCollider(physics.createBoxShape(Vector3(20, 0.5f, 20)), identity);
        box->addCollider(physics.createBoxShape(Vector3(0.5f, 0.5f, 0.5f)), identity);
    }
};

uint64_t result(const char* data, uint32_t length) {
    return (uint64_t(reinterpret_cast<uintptr_t>(data)) << 32) | length;
}

void integer(char*& out, int value) {
    if (value < 0) {
        *out++ = '-';
        value = -value;
    }
    char digits[12];
    int count = 0;
    do {
        digits[count++] = '0' + value % 10;
        value /= 10;
    } while (value);
    while (count) *out++ = digits[--count];
}
} // namespace

extern "C" uint32_t alloc(uint32_t size) {
    return size < sizeof(request) ? uint32_t(reinterpret_cast<uintptr_t>(request)) : 0;
}

extern "C" uint64_t invoke(const char* input, uint32_t length) {
    static Simulation simulation;
    constexpr char tick[] = "{\"operation\":\"room.tick\"";
    constexpr char event[] = "{\"operation\":\"room.input\"";
    if (length >= sizeof(event) - 1 && !std::memcmp(input, event, sizeof(event) - 1)) {
        simulation.box->setLinearVelocity(Vector3(2, 0, 0));
    }
    if (length < sizeof(tick) - 1 || std::memcmp(input, tick, sizeof(tick) - 1))
        return result("null", 4);

    // This fixture's release declares 20 Hz.
    simulation.world->update(0.05f);
    const auto position = simulation.box->getTransform().getPosition();
    char* out = snapshot;
    *out++ = '[';
    integer(out, int(position.x * 1000));
    *out++ = ',';
    integer(out, int(position.y * 1000));
    *out++ = ']';
    return result(snapshot, uint32_t(out - snapshot));
}


// Link with --wrap to give the standalone libc an empty environment and no
// file descriptors without granting the worker WASI imports.
extern "C" int __wrap___wasi_fd_close(int) { return 8; }
extern "C" int __wrap___wasi_environ_sizes_get(size_t* count, size_t* size) {
    *count = *size = 0;
    return 0;
}
extern "C" int __wrap___wasi_environ_get(char**, char*) { return 0; }
