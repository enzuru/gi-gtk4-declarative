* 0.8.0
    - First release. Declarative libadwaita widgets on top of
      gi-gtk4-declarative: `IsBin` instances for the single-child
      widgets, the two toolbar-view slots, and a declarative
      `AdwTabView`.
    - Built as `GHC2024`, which needs GHC 9.10 or newer. A package that
      depends on this one picks its own edition.
    - A tab whose close is being asked about keeps its widget until the
      answer comes. Replacing it then left the old page in the view
      beside the new one, because `adw_tab_view_close_page` does
      nothing for a page with a close waiting on it.
    - A patch of an `AdwTabView` touches the widget in the page that is
      showing and no other. A page is brought up to date when it comes
      up for showing, against the markup it was last patched against. A
      page also keeps its handlers between renders, so a view of
      twenty-four pages connects them once rather than per render.
