/*
 * The helper owns the Xlib connection so a fatal X11 I/O error only ends
 * this display. Standard input and output are a private binary pipe.
 */
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/XTest.h>
#include <X11/extensions/Xcomposite.h>
#include <X11/extensions/Xdamage.h>
#include <errno.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum Message { Ready = 1, WindowInfo, Closed, Pixels };
enum Command { Focus = 1, Motion, Button, Key, Resize, Close, ClearInput, Raise };
enum { MaxDimension = 4096, MaxWindows = 128 };
typedef struct {
    uint32_t kind, id;
    int32_t x, y, width, height;
    uint32_t parent, flags, length;
} MessageHeader;
typedef struct {
    uint32_t kind, id;
    int32_t x, y, detail, down;
} InputCommand;
_Static_assert(sizeof(MessageHeader) == 36 && sizeof(InputCommand) == 24, "Wire layout");

typedef struct {
    Window id;
    Pixmap pixmap;
    Damage damage;
    int dirty;
} TrackedWindow;

static Display *display;
static Window root, focused;
static int damageEvent;
static Atom wmProtocols, wmDelete, wmTakeFocus, netName, utf8;
static TrackedWindow windows[MaxWindows];
static unsigned char keys[256], buttons[8];

static int ignore_x_error(Display *connection, XErrorEvent *error)
{
    (void)connection;
    (void)error;
    // Windows can disappear at any time between reading an event and querying them.
    return 0;
}

static void emit(MessageHeader header, const void *data)
{
    if (fwrite(&header, sizeof(header), 1, stdout) != 1 ||
        (header.length && fwrite(data, 1, header.length, stdout) != header.length) ||
        fflush(stdout) != 0)
        exit(0);
}

static TrackedWindow *find(Window id)
{
    for (size_t index = 0; index < MaxWindows; ++index)
        if (windows[index].id == id)
            return &windows[index];
    return NULL;
}

static void publish_info(TrackedWindow *window)
{
    XWindowAttributes a;
    if (!XGetWindowAttributes(display, window->id, &a))
        return;

    Window parent = None;
    XGetTransientForHint(display, window->id, &parent);
    if (a.override_redirect && parent == None)
        parent = focused;

    Atom actual;
    int format;
    unsigned long count, remaining;
    unsigned char *title = NULL;
    if (XGetWindowProperty(display, window->id, netName, 0, 256, False,
                           utf8, &actual, &format, &count, &remaining, &title) != Success ||
        actual != utf8 || format != 8 || count == 0) {
        if (title)
            XFree(title);
        title = NULL;
        char *legacy = NULL;
        if (XFetchName(display, window->id, &legacy) && legacy)
            title = (unsigned char *)legacy;
        count = title ? strnlen((char *)title, 1024) : 0;
    }

    emit((MessageHeader){ .kind = WindowInfo, .id = (uint32_t)window->id,
                         .x = a.x, .y = a.y, .width = a.width, .height = a.height,
                         .parent = (uint32_t)parent, .flags = a.override_redirect,
                         .length = (uint32_t)count }, title);
    if (title)
        XFree(title);
}

static void track(Window id)
{
    XWindowAttributes a;
    if (find(id) || !XGetWindowAttributes(display, id, &a) ||
        a.class == InputOnly || a.map_state != IsViewable)
        return;
    for (size_t index = 0; index < MaxWindows; ++index) {
        if (windows[index].id)
            continue;
        TrackedWindow *window = &windows[index];
        window->id = id;
        window->dirty = 1;
        window->damage = XDamageCreate(display, id, XDamageReportNonEmpty);
        XSelectInput(display, id, PropertyChangeMask);
        publish_info(window);
        return;
    }
}

static void forget(Window id)
{
    TrackedWindow *window = find(id);
    if (!window)
        return;
    if (window->damage)
        XDamageDestroy(display, window->damage);
    if (window->pixmap)
        XFreePixmap(display, window->pixmap);
    *window = (TrackedWindow){0};
    if (focused == id)
        focused = None;
    emit((MessageHeader){ .kind = Closed, .id = (uint32_t)id }, NULL);
}

static void window_event(XEvent *event)
{
    if (event->type == damageEvent) {
        XDamageNotifyEvent *damage = (XDamageNotifyEvent *)event;
        TrackedWindow *window = find(damage->drawable);
        if (window && window->damage == damage->damage)
            window->dirty = 1;
        return;
    }

    TrackedWindow *window;
    switch (event->type) {
    case MapRequest:
        XMapWindow(display, event->xmaprequest.window);
        break;
    case MapNotify:
        if (event->xmap.event == root)
            track(event->xmap.window);
        break;
    case UnmapNotify:
        if (event->xunmap.event == root)
            forget(event->xunmap.window);
        break;
    case DestroyNotify:
        forget(event->xdestroywindow.window);
        break;
    case ConfigureRequest: {
        XConfigureRequestEvent *request = &event->xconfigurerequest;
        XWindowChanges changes = {
            .x = request->x, .y = request->y, .width = request->width, .height = request->height,
            .border_width = request->border_width, .sibling = request->above, .stack_mode = request->detail
        };
        XConfigureWindow(display, request->window, (unsigned int)request->value_mask, &changes);
        break;
    }
    case ConfigureNotify:
        window = find(event->xconfigure.window);
        if (window) {
            if (window->pixmap)
                XFreePixmap(display, window->pixmap);
            window->pixmap = None;
            window->dirty = 1;
            publish_info(window);
        }
        break;
    case PropertyNotify:
        window = find(event->xproperty.window);
        if (window && (event->xproperty.atom == netName || event->xproperty.atom == XA_WM_NAME ||
                       event->xproperty.atom == XA_WM_TRANSIENT_FOR))
            publish_info(window);
        break;
    }
}

static void publish_pixels(TrackedWindow *window)
{
    XWindowAttributes a;
    if (!window->dirty)
        return;
    window->dirty = 0;
    XDamageSubtract(display, window->damage, None, None);
    if (!XGetWindowAttributes(display, window->id, &a) || a.map_state != IsViewable ||
        a.width <= 0 || a.height <= 0 || a.width > MaxDimension || a.height > MaxDimension)
        return;
    if (!window->pixmap)
        window->pixmap = XCompositeNameWindowPixmap(display, window->id);
    XImage *image = XGetImage(display, window->pixmap, 0, 0,
                              (unsigned int)a.width, (unsigned int)a.height, AllPlanes, ZPixmap);
    if (!image)
        return;

    uint32_t length = (uint32_t)a.width * (uint32_t)a.height * 4;
    MessageHeader header = { .kind = Pixels, .id = (uint32_t)window->id,
                             .width = a.width, .height = a.height, .length = length };
    if (image->bits_per_pixel == 32 && image->byte_order == LSBFirst &&
        image->bytes_per_line == a.width * 4 && a.visual->red_mask == 0xff0000 &&
        a.visual->green_mask == 0xff00 && a.visual->blue_mask == 0xff) {
        emit(header, image->data);
    } else {
        uint32_t *buffer = malloc(length);
        if (buffer) {
            for (int y = 0; y < a.height; ++y)
                for (int x = 0; x < a.width; ++x)
                    buffer[y * a.width + x] = (uint32_t)XGetPixel(image, x, y);
            emit(header, buffer);
            free(buffer);
        }
    }
    XDestroyImage(image);
}

static int supports(Window window, Atom protocol)
{
    Atom *protocols = NULL;
    int count = 0, found = 0;
    if (XGetWMProtocols(display, window, &protocols, &count)) {
        for (int i = 0; i < count; ++i)
            found |= protocols[i] == protocol;
        XFree(protocols);
    }
    return found;
}

static void send_protocol(Window window, Atom protocol)
{
    XEvent message = {0};
    message.xclient.type = ClientMessage;
    message.xclient.window = window;
    message.xclient.message_type = wmProtocols;
    message.xclient.format = 32;
    message.xclient.data.l[0] = (long)protocol;
    message.xclient.data.l[1] = CurrentTime;
    XSendEvent(display, window, False, NoEventMask, &message);
}

static void pointer(Window id, int x, int y)
{
    Window child;
    int rootX, rootY;
    if (XTranslateCoordinates(display, id, root, x, y, &rootX, &rootY, &child))
        XTestFakeMotionEvent(display, DefaultScreen(display), rootX, rootY, CurrentTime);
}

static void input(InputCommand command)
{
    if (command.kind == ClearInput) {
        for (size_t i = 0; i < sizeof(keys); ++i) {
            if (keys[i])
                XTestFakeKeyEvent(display, (unsigned int)i, False, CurrentTime);
        }
        for (size_t i = 1; i < sizeof(buttons); ++i) {
            if (buttons[i])
                XTestFakeButtonEvent(display, (unsigned int)i, False, CurrentTime);
        }
        memset(keys, 0, sizeof(keys));
        memset(buttons, 0, sizeof(buttons));
        XFlush(display);
        return;
    }

    Window id = command.id;
    if (!find(id))
        return;

    switch (command.kind) {
    case Focus:
        XRaiseWindow(display, id);
        XSetInputFocus(display, id, RevertToPointerRoot, CurrentTime);
        if (supports(id, wmTakeFocus))
            send_protocol(id, wmTakeFocus);
        focused = id;
        break;
    case Raise:
        XRaiseWindow(display, id);
        break;
    case Motion:
        pointer(id, command.x, command.y);
        break;
    case Button:
        if (command.detail > 0 && command.detail < (int)sizeof(buttons)) {
            pointer(id, command.x, command.y);
            XTestFakeButtonEvent(display, (unsigned int)command.detail, command.down != 0, CurrentTime);
            buttons[command.detail] = command.down != 0;
        }
        break;
    case Key:
        if (command.detail >= 8 && command.detail < (int)sizeof(keys)) {
            XTestFakeKeyEvent(display, (unsigned int)command.detail, command.down != 0, CurrentTime);
            keys[command.detail] = command.down != 0;
        }
        break;
    case Resize:
        if (command.x > 0 && command.y > 0 && command.x <= MaxDimension && command.y <= MaxDimension)
            XResizeWindow(display, id, (unsigned int)command.x, (unsigned int)command.y);
        break;
    case Close:
        if (supports(id, wmDelete)) {
            send_protocol(id, wmDelete);
        } else {
            XKillClient(display, id);
        }
        break;
    }
    XFlush(display);
}

int main(void)
{
    display = XOpenDisplay(NULL);
    if (!display) {
        fputs("Could not connect to the private X11 display.\n", stderr);
        return 1;
    }
    int eventBase, errorBase, major, minor;
    if (!XCompositeQueryExtension(display, &eventBase, &errorBase) ||
        !XCompositeQueryVersion(display, &major, &minor) ||
        (major == 0 && minor < 2) ||
        !XDamageQueryExtension(display, &eventBase, &errorBase) ||
        !XDamageQueryVersion(display, &major, &minor)) {
        fputs("The required X11 compositing extensions are unavailable.\n", stderr);
        return 1;
    }
    damageEvent = eventBase + XDamageNotify;
    if (!XTestQueryExtension(display, &eventBase, &errorBase, &major, &minor) ||
        !XQueryExtension(display, "SECURITY", &major, &eventBase, &errorBase)) {
        fputs("The required X11 input or authorization extension is unavailable.\n", stderr);
        return 1;
    }

    root = DefaultRootWindow(display);
    netName = XInternAtom(display, "_NET_WM_NAME", False);
    utf8 = XInternAtom(display, "UTF8_STRING", False);
    wmProtocols = XInternAtom(display, "WM_PROTOCOLS", False);
    wmDelete = XInternAtom(display, "WM_DELETE_WINDOW", False);
    wmTakeFocus = XInternAtom(display, "WM_TAKE_FOCUS", False);
    XSetErrorHandler(ignore_x_error);
    XCompositeRedirectSubwindows(display, root, CompositeRedirectManual);
    XSelectInput(display, root, SubstructureRedirectMask | SubstructureNotifyMask);
    XSync(display, False);
    emit((MessageHeader){ .kind = Ready }, NULL);

    struct pollfd fds[] = { { STDIN_FILENO, POLLIN, 0 }, { ConnectionNumber(display), POLLIN, 0 } };
    InputCommand command;
    size_t received = 0;
    for (;;) {
        if (poll(fds, 2, 16) < 0) {
            if (errno == EINTR)
                continue;
            return 1;
        }
        if (fds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
            ssize_t count = read(STDIN_FILENO, (char *)&command + received, sizeof(command) - received);
            if (count <= 0)
                break;
            received += (size_t)count;
            if (received == sizeof(command)) {
                input(command);
                received = 0;
            }
        }
        for (int events = 0; events < 256 && XPending(display); ++events) {
            XEvent event;
            XNextEvent(display, &event);
            window_event(&event);
        }
        for (size_t index = 0; index < MaxWindows; ++index)
            if (windows[index].id)
                publish_pixels(&windows[index]);
    }
    XCloseDisplay(display);
    return 0;
}
