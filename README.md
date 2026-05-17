# ObanWebUI

`ObanWebUI` is an open-source dashboard for `Oban`, built with `Phoenix LiveView` and `TailwindCSS`.

It is designed as a drop-in alternative to `Oban Web` for teams that want a free, self-hosted UI.

## What it does

- Displays job states counters
- Shows runtime activity chart with configurable refresh interval
- Lists jobs with filtering and pagination
- Supports job actions (`retry`, `cancel`, `delete`)
- Supports queue actions (`pause`, `resume`)

## Installation

Repository is public, so you can use it directly from GitHub:

```elixir
def deps do
  [
    {:oban_webui, git: "https://github.com/123fahrschule/oban_webui.git", branch: "main"}
  ]
end
```

For local development you can still use a path dependency:

```elixir
{:oban_webui, path: "../oban_webui"}
```

Or from Hex (when published):

```elixir
 {:oban_webui, github: "123fahrschule/oban_webui"}
```

## Router setup

In your Phoenix router:

```elixir
defmodule MyAppWeb.Router do
  use MyAppWeb, :router
  import Oban.Web.Router
  import ObanWebUI.Router

  scope "/admin" do
    pipe_through :browser

    # Official Oban Web
    oban_dashboard "/oban", oban: MyApp.Oban

    # This library (unique macro name, no conflict)
    oban_webui_dashboard "/oban-ui", oban: MyApp.Oban
  end
end
```

Options:

- `oban:` Oban instance name (`Oban` by default)
- `page_size:` jobs per page (`25` by default)
- `as:` route helper prefix (defaults to macro name: `:oban_webui_dashboard` or `:oban_ui`)
- `live_session:` live session name (`:oban_web_ui` by default)

You can also call `oban_ui "/oban-ui", oban: MyApp.Oban` if you prefer a shorter macro name.

## Cognit integrated router setup

`ObanWebUI` also ships a Cognit-based LiveView for applications that already use
Cognit and want the jobs UI to render inside their existing authenticated layout
instead of looking like a separate dashboard page.

There are two integration styles.

### Mount inside an existing `live_session`

Use this when the host application already has an authenticated LiveView session
with its own `root_layout`, `layout`, `on_mount` hooks, locale hooks, sidebar
hooks, and so on:

```elixir
defmodule MyAppWeb.Router do
  use MyAppWeb, :router
  import ObanWebUI.Router

  scope "/admin", MyAppWeb.Admin do
    pipe_through [:browser, :require_authenticated_user]

    live_session :admin,
      root_layout: {MyAppWeb.Layouts, :root},
      layout: {MyAppWeb.Layouts, :app},
      on_mount: [MyAppWeb.UserAuth] do
      live "/", DashboardLive
      oban_webui_live_route "/background-jobs"
    end
  end
end
```

In this mode the LiveView is rendered as part of the host application's layout.
It defaults to the `Oban` instance and a page size of `25`.

### Mount as its own Cognit LiveView session

Use this when you want ObanWebUI to create the LiveView session, but still render
inside the host application's layouts and auth hooks:

```elixir
defmodule MyAppWeb.Router do
  use MyAppWeb, :router
  import ObanWebUI.Router

  scope "/admin" do
    pipe_through [:browser, :require_authenticated_user]

    oban_webui_cognit_dashboard "/background-jobs",
      oban: MyApp.Oban,
      page_size: 50,
      root_layout: {MyAppWeb.Layouts, :root},
      layout: {MyAppWeb.Layouts, :app},
      on_mount: [MyAppWeb.UserAuth]
  end
end
```

The Cognit route exposes the same job and queue management actions as the
standalone dashboard, but leaves page chrome, navigation, authentication, and
overall spacing to the host app.

## Tailwind

All UI markup uses Tailwind utility classes. No global CSS overrides are required.

## License

This project is licensed under the MIT License.
See [LICENSE](./LICENSE).

## Credits

Initial version of this library and UI implementation was built by Codex (GPT-5) in collaboration with the project owner.
