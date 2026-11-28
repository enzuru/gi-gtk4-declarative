{-# OPTIONS_GHC -fno-warn-missing-signatures #-}

-- | Tests for the declarative tab view.
--
-- A tab is matched with the tab of the render before by its key, so
-- every test here is about what a key does: keeping a widget, adding a
-- page, taking one away, and the question a close button asks.
module GI.Gtk.Declarative.Adwaita.TabViewTest where

import           Control.Concurrent.STM
import           Control.Monad                  ( foldM )
import           Data.Foldable                  ( for_ )
import           Data.Int                       ( Int32 )
import           Data.Text                      ( Text )
import           Data.Vector                    ( Vector )
import qualified Data.Text                     as Text
import qualified Data.Vector                   as Vector
import qualified GI.Adw                        as Adw
import qualified GI.Gtk                        as Gtk
import           Hedgehog                hiding ( label )
import qualified Hedgehog.Gen                  as Gen
import qualified Hedgehog.Range                as Range

import           GI.Gtk.Declarative
import           GI.Gtk.Declarative.Adwaita.TabView
import           GI.Gtk.Declarative.Adwaita.TestUtils
import           GI.Gtk.Declarative.EventSource
import           GI.Gtk.Declarative.State

-- | The events the mapped markup is read as.
newtype Outer = Wrapped Event
  deriving (Eq, Show)

data Event
  = Chose Text
  | Reordered (Vector Text)
  | Closing Text
  | Pressed Text
  deriving (Eq, Show)

-- * Markup

-- | Tabs holding a label each, named by key and title.
labelTabs :: [(Text, Text)] -> TabViewParams Event
labelTabs items =
  defaultTabViewParams { tabs = Vector.fromList (map each items) }
 where
  each (key, title) =
    Tab key title (widget Gtk.Label [#label := ("in " <> title)])

-- | Tabs holding a button each, which is a widget with a state of its
-- own: whether it is pressed.
buttonTabs :: [(Text, Text)] -> TabViewParams Event
buttonTabs items =
  defaultTabViewParams { tabs = Vector.fromList (map each items) }
 where
  each (key, title) = Tab
    key
    title
    (widget Gtk.ToggleButton [#label := title, on #toggled (Pressed key)])

-- | Tabs holding a button each, whose event says which render drew
-- it, so a page that was patched again can be told from one that was
-- left alone.
stampedTabs :: Text -> [(Text, Text)] -> TabViewParams Event
stampedTabs stamp items =
  defaultTabViewParams { tabs = Vector.fromList (map each items) }
 where
  each (key, title) = Tab
    key
    title
    (widget Gtk.ToggleButton
            [#label := title, on #toggled (Pressed (key <> stamp))]
    )

asking :: TabViewParams Event -> TabViewParams Event
asking params = params { onClosePage = Just Closing }

markup :: TabViewParams Event -> Widget Event
markup = tabView []

-- * Rendering and patching

-- | Render markup into a window, and give back the window, the state,
-- and the tab view itself.
--
-- The window is never presented. A tab view holds real widgets rather
-- than rows built for what is on screen, so there is nothing to wait
-- for.
openView :: Widget Event -> IO (Gtk.Window, SomeState, Adw.TabView)
openView first = runUI $ do
  state   <- create first
  widget' <- someStateWidget state
  window  <- Gtk.new Gtk.Window []
  Gtk.windowSetChild window (Just widget')
  view <- Gtk.unsafeCastTo Adw.TabView widget'
  pure (window, state, view)

-- | Render the first markup, patch it with each of the others in turn,
-- and hand the tab view to the action.
renderTabs :: [Widget Event] -> (Adw.TabView -> IO a) -> IO a
renderTabs []             _ = fail "renderTabs: no markup to render"
renderTabs (first : rest) f = do
  (window, state, view) <- openView first
  _                     <- foldM step (state, first) rest
  result                <- runUI (f view)
  runUI (Gtk.windowDestroy window)
  pure result
 where
  step (state, old) new = do
    state' <- runUI (patch' state old new)
    pure (state', new)

-- | The titles of the pages, in the order the view has them.
pageTitles :: Adw.TabView -> IO [Text]
pageTitles view = eachPage view Adw.tabPageGetTitle

-- | The widget in each page, in the order the view has them.
pageChildren :: Adw.TabView -> IO [Gtk.Widget]
pageChildren view = eachPage view Adw.tabPageGetChild

eachPage :: Adw.TabView -> (Adw.TabPage -> IO a) -> IO [a]
eachPage view f = do
  count <- Adw.tabViewGetNPages view
  traverse (\index -> f =<< Adw.tabViewGetNthPage view index)
           [0 .. count - 1 :: Int32]

-- | What the widget in each page says, in the order the view has
-- them. A page that was not patched still says what it said.
pageLabels :: Adw.TabView -> IO [Text]
pageLabels view = do
  children <- pageChildren view
  labels   <- traverse (Gtk.castTo Gtk.Label) children
  traverse (maybe (pure "not a label") (`Gtk.get` #label)) labels

-- | Select the page at this position, which is what clicking its tab
-- does. No render follows it.
selectPage :: Adw.TabView -> Int32 -> IO ()
selectPage view position = do
  chosen <- Adw.tabViewGetNthPage view position
  Adw.tabViewSetSelectedPage view chosen

-- | The same, for a test that is not already on the main loop's
-- thread. Calling this from inside an action that 'renderTabs' runs
-- waits for the loop from the loop, which waits for ever.
selectFromTheTab :: Adw.TabView -> Int32 -> IO ()
selectFromTheTab view = runUI . selectPage view

-- | Close the page at this position, the way the close button on a tab
-- does. Clicking that button cannot be made to happen from code, and
-- this is the signal it sends.
closeFromButton :: Adw.TabView -> Int32 -> IO ()
closeFromButton view position = runUI $ do
  closing <- Adw.tabViewGetNthPage view position
  Adw.tabViewClosePage view closing

-- * The tests

prop_tabs_are_rendered = withTests 1 . property $ do
  (titles, labels) <- evalIO $ renderTabs
    [markup (labelTabs [("a", "First"), ("b", "Second")])]
    (\view -> (,) <$> pageTitles view <*> descendantLabels view)
  titles === ["First", "Second"]
  labels === ["in First", "in Second"]

-- | A tab that keeps its key keeps its page and the widget in it, so a
-- widget with a state of its own keeps that too.
prop_a_tab_that_keeps_its_key_keeps_its_widget = withTests 1 . property $ do
  (same, pressed) <- evalIO $ do
    let first  = markup (buttonTabs [("a", "First"), ("b", "Second")])
        second = markup (buttonTabs [("a", "First"), ("b", "Renamed")])
    (window, state, view) <- openView first
    -- Press the button in the first tab, which is a state GTK holds
    -- and the markup says nothing about.
    before                <- runUI $ do
      children <- pageChildren view
      case children of
        (first' : _) -> do
          button <- Gtk.unsafeCastTo Gtk.ToggleButton first'
          Gtk.toggleButtonSetActive button True
          pure first'
        [] -> fail "no pages"
    _      <- runUI (patch' state first second)
    result <- runUI $ do
      children <- pageChildren view
      case children of
        (first' : _) -> do
          button  <- Gtk.unsafeCastTo Gtk.ToggleButton first'
          active  <- Gtk.toggleButtonGetActive button
          pure (first' == before, active)
        [] -> fail "no pages"
    runUI (Gtk.windowDestroy window)
    pure result
  same === True
  pressed === True

-- | A page holds the widget it was made with, so a tab whose widget
-- has to be replaced is a page that has to be made again. It keeps its
-- key, its title, and its place.
prop_a_tab_whose_widget_is_replaced_keeps_its_place =
  withTests 1 . property $ do
    (titles, kinds) <- evalIO $ do
      let labels = markup (labelTabs [("a", "First"), ("b", "Second")])
          mixed  = markup
            defaultTabViewParams
              { tabs =
                [ Tab "a" "First" (widget Gtk.ToggleButton [#label := ("one" :: Text)])
                , Tab "b" "Second" (widget Gtk.Label [#label := ("two" :: Text)])
                ]
              }
      (window, state, view) <- openView labels
      _                     <- runUI (patch' state labels mixed)
      result                <- runUI
        ((,) <$> pageTitles view <*> kindsOf view)
      runUI (Gtk.windowDestroy window)
      pure result
    titles === ["First", "Second"]
    kinds === ["button", "other"]

-- | A key that was not there before is a page that was not there
-- before, and the pages end up in the order the vector is in.
prop_a_new_key_is_appended_in_the_right_place = withTests 1 . property $ do
  titles <- evalIO $ renderTabs
    [ markup (labelTabs [("a", "First"), ("b", "Second")])
    , markup (labelTabs [("a", "First"), ("c", "Middle"), ("b", "Second")])
    ]
    pageTitles
  titles === ["First", "Middle", "Second"]

-- | A tab the markup no longer names closes, and nobody is asked about
-- it, even though somebody is there to ask.
prop_a_dropped_key_closes_without_asking = withTests 1 . property $ do
  (titles, events) <- evalIO $ do
    received <- newTBQueueIO 10
    let first  = markup (asking (labelTabs [("a", "First"), ("b", "Second")]))
        second = markup (asking (labelTabs [("a", "First")]))
    (window, state, view) <- openView first
    sub    <- runUI (subscribe first state (atomically . writeTBQueue received))
    _      <- runUI (patch' state first second)
    titles <- runUI (pageTitles view)
    runUI $ do
      cancel sub
      Gtk.windowDestroy window
    events <- atomically (flushTBQueue received)
    pure (titles, events)
  titles === ["First"]
  events === []

-- | A close from the tab's own button asks, and the page stays until
-- the answer comes back in a later render.
prop_a_close_from_the_button_waits_for_the_answer = withTests 1 . property $ do
  (asked, afterAsking, afterNo, askedAgain, afterYes) <- evalIO $ do
    received <- newTBQueueIO 10
    let both  = markup (asking (labelTabs [("a", "First"), ("b", "Second")]))
        no    = markup (asking (labelTabs [("a", "First"), ("b", "Second")]))
          { closeAnswer = Just ("b", False)
          }
        yes = markup
          (asking (labelTabs [("a", "First")])) { closeAnswer = Just ("b", True)
                                                }
    (window, state, view) <- openView both
    sub <- runUI (subscribe both state (atomically . writeTBQueue received))

    -- Somebody clicks the close button on the second tab.
    closeFromButton view 1
    asked       <- atomically (flushTBQueue received)
    afterAsking <- runUI (pageTitles view)

    -- The program says no, and the tab stays.
    _           <- runUI (patch' state both no)
    afterNo     <- runUI (pageTitles view)

    -- The button still works, which says that refusing left the page
    -- as it was.
    closeFromButton view 1
    askedAgain <- atomically (flushTBQueue received)

    -- The program says yes, and takes the tab out of the markup, which
    -- is what a program does once it knows the answer.
    _          <- runUI (patch' state no yes)
    afterYes   <- runUI (pageTitles view)
    runUI $ do
      cancel sub
      Gtk.windowDestroy window
    pure (asked, afterAsking, afterNo, askedAgain, afterYes)
  asked === [Closing "b"]
  afterAsking === ["First", "Second"]
  afterNo === ["First", "Second"]
  askedAgain === [Closing "b"]
  afterYes === ["First"]

-- | Nothing stops a person clicking the close button on a second tab
-- while the first is still being asked about, so a close waits for its
-- own answer rather than for the next one.
prop_two_closes_can_wait_at_once = withTests 1 . property $ do
  (asked, waiting, afterYes, afterNo) <- evalIO $ do
    received <- newTBQueueIO 10
    let both = markup (asking (labelTabs [("a", "First"), ("b", "Second")]))
        yes  = markup
          (asking (labelTabs [("b", "Second")])) { closeAnswer = Just ("a", True)
                                                 }
        no = markup (asking (labelTabs [("b", "Second")]))
          { closeAnswer = Just ("b", False)
          }
    (window, state, view) <- openView both
    sub      <- runUI (subscribe both state (atomically . writeTBQueue received))
    closeFromButton view 0
    closeFromButton view 1
    asked    <- atomically (flushTBQueue received)
    waiting  <- runUI (pageTitles view)
    _        <- runUI (patch' state both yes)
    afterYes <- runUI (pageTitles view)
    _        <- runUI (patch' state yes no)
    afterNo  <- runUI (pageTitles view)
    runUI $ do
      cancel sub
      Gtk.windowDestroy window
    pure (asked, waiting, afterYes, afterNo)
  asked === [Closing "a", Closing "b"]
  waiting === ["First", "Second"]
  afterYes === ["Second"]
  afterNo === ["Second"]

-- | A view with nobody to ask holds nothing open: the close button
-- does nothing at all, and taking the tab out of the markup is what
-- closes it.
prop_a_close_with_nobody_to_ask_does_nothing = withTests 1 . property $ do
  titles <- evalIO $ do
    let only = markup (labelTabs [("a", "First"), ("b", "Second")])
    (window, _state, view) <- openView only
    closeFromButton view 1
    titles <- runUI (pageTitles view)
    runUI (Gtk.windowDestroy window)
    pure titles
  titles === ["First", "Second"]

-- | Somebody else selecting a tab emits. A selection this markup asked
-- for does not, because a program does not need telling what it just
-- said.
prop_selecting_a_tab_emits = withTests 1 . property $ do
  (fromMarkup, fromElsewhere) <- evalIO $ do
    received <- newTBQueueIO 10
    let chosen = (labelTabs [("a", "First"), ("b", "Second")])
          { onSelected = Just Chose
          }
        first  = markup chosen
        second = markup chosen { selected = Just "b" }
    (window, state, view) <- openView first
    sub <- runUI (subscribe first state (atomically . writeTBQueue received))
    _          <- runUI (patch' state first second)
    fromMarkup <- atomically (flushTBQueue received)
    runUI $ do
      chosen' <- Adw.tabViewGetNthPage view 0
      Adw.tabViewSetSelectedPage view chosen'
    fromElsewhere <- atomically (flushTBQueue received)
    runUI $ do
      cancel sub
      Gtk.windowDestroy window
    pure (fromMarkup, fromElsewhere)
  fromMarkup === []
  fromElsewhere === [Chose "a"]

-- | Dragging a tab somewhere else reports every key, in the order they
-- are in now.
prop_reordering_a_tab_emits_the_new_order = withTests 1 . property $ do
  events <- evalIO $ do
    received <- newTBQueueIO 10
    let dragged = markup
          (labelTabs [("a", "First"), ("b", "Second"), ("c", "Third")])
            { onReordered = Just Reordered
            }
    (window, state, view) <- openView dragged
    sub <- runUI (subscribe dragged state (atomically . writeTBQueue received))
    runUI $ do
      moved <- Adw.tabViewGetNthPage view 2
      _     <- Adw.tabViewReorderPage view moved 0
      pure ()
    events <- atomically (flushTBQueue received)
    runUI $ do
      cancel sub
      Gtk.windowDestroy window
    pure events
  events === [Reordered ["c", "a", "b"]]

-- | A widget in a tab emits through the view, which is what says the
-- tabs are subscribed to.
prop_a_widget_in_a_tab_emits_its_events = withTests 1 . property $ do
  events <- evalIO $ do
    received <- newTBQueueIO 10
    let buttons = markup (buttonTabs [("a", "First"), ("b", "Second")])
    (window, state, view) <- openView buttons
    sub <- runUI (subscribe buttons state (atomically . writeTBQueue received))
    runUI $ do
      children <- pageChildren view
      case children of
        (_ : second : _) -> do
          button <- Gtk.unsafeCastTo Gtk.ToggleButton second
          Gtk.toggleButtonSetActive button True
        _ -> fail "no pages"
    events <- atomically (flushTBQueue received)
    runUI $ do
      cancel sub
      Gtk.windowDestroy window
    pure events
  events === [Pressed "b"]

-- | A tab view whose attributes cannot be patched into the new ones is
-- built again, tabs and all.
prop_a_tab_view_that_cannot_be_patched_is_built_again =
  withTests 1 . property $ do
    (built, titles) <- evalIO $ do
      let attributed as =
            tabView as (labelTabs [("a", "First")]) :: Widget Event
          first  = attributed [#name := ("tabs" :: Text), #widthRequest := 40]
          second = attributed [#name := ("tabs" :: Text)]
      state  <- runUI (create first)
      before <- runUI (someStateWidget state)
      state' <- runUI (patch' state first second)
      after  <- runUI (someStateWidget state')
      view   <- runUI (Gtk.unsafeCastTo Adw.TabView after)
      titles' <- runUI (pageTitles view)
      pure (before /= after, titles')
    built === True
    titles === ["First"]

-- | Tabs that are mapped into another event type emit the mapped
-- event, which is what putting one view function inside another does.
prop_mapped_tabs_emit_mapped_events = withTests 1 . property $ do
  events <- evalIO $ do
    received <- newTBQueueIO 10
    let inner = markup (buttonTabs [("a", "First")])
        outer = Wrapped <$> inner
    (window, state, view) <- runUI $ do
      state'  <- create outer
      widget' <- someStateWidget state'
      window' <- Gtk.new Gtk.Window []
      Gtk.windowSetChild window' (Just widget')
      view' <- Gtk.unsafeCastTo Adw.TabView widget'
      pure (window', state', view')
    sub <- runUI (subscribe outer state (atomically . writeTBQueue received))
    runUI $ do
      children <- pageChildren view
      case children of
        (first : _) -> do
          button <- Gtk.unsafeCastTo Gtk.ToggleButton first
          Gtk.toggleButtonSetActive button True
        [] -> fail "no pages"
    events <- atomically (flushTBQueue received)
    runUI $ do
      cancel sub
      Gtk.windowDestroy window
    pure events
  events === [Wrapped (Pressed "a")]

-- * A close that is waiting, and what happens around it

-- | Nothing stops a person clicking the close button twice on a tab
-- that is still being asked about. The second click is not a second
-- question: the program has been asked and has not answered.
--
-- The close is finished once when the answer comes, which is what this
-- is really about. Finishing a close twice is a page handed back to a
-- view that no longer holds it, and libadwaita says so through GLib.
prop_a_second_click_on_a_waiting_tab_asks_no_twice =
  withTests 1 . property $ do
    (asked, afterYes) <- evalIO $ do
      received <- newTBQueueIO 10
      let both = markup (asking (labelTabs [("a", "First"), ("b", "Second")]))
          yes  = markup (asking (labelTabs [("a", "First")]))
            { closeAnswer = Just ("b", True)
            }
      (window, state, view) <- openView both
      sub <- runUI (subscribe both state (atomically . writeTBQueue received))
      closeFromButton view 1
      closeFromButton view 1
      asked'    <- atomically (flushTBQueue received)
      _         <- runUI (patch' state both yes)
      afterYes' <- runUI (pageTitles view)
      runUI $ do
        cancel sub
        Gtk.windowDestroy window
      pure (asked', afterYes')
    asked === [Closing "b"]
    afterYes === ["First"]

-- | A tab being asked about whose widget has to be replaced in the
-- meantime. The page the close is waiting on is gone by the time the
-- answer arrives, and the answer is about the page that took its
-- place.
prop_a_close_waits_through_a_replaced_widget = withTests 1 . property $ do
  (asked, afterYes) <- evalIO $ do
    received <- newTBQueueIO 10
    let both  = markup (asking (labelTabs [("a", "First"), ("b", "Second")]))
        mixed = markup
          (asking defaultTabViewParams
            { tabs =
              [ Tab "a" "First" (widget Gtk.ToggleButton [#label := ("one" :: Text)])
              , Tab "b" "Second" (widget Gtk.Label [#label := ("in Second" :: Text)])
              ]
            }
          )
        yes = markup (asking (labelTabs [("b", "Second")]))
          { closeAnswer = Just ("a", True)
          }
    (window, state, view) <- openView both
    sub <- runUI (subscribe both state (atomically . writeTBQueue received))
    -- The close button on the showing tab, which is the one whose
    -- widget the next render replaces.
    closeFromButton view 0
    asked'    <- atomically (flushTBQueue received)
    _         <- runUI (patch' state both mixed)
    _         <- runUI (patch' state mixed yes)
    afterYes' <- runUI (pageTitles view)
    runUI $ do
      cancel sub
      Gtk.windowDestroy window
    pure (asked', afterYes')
  asked === [Closing "a"]
  afterYes === ["Second"]

-- | The replacement a waiting close held up lands on the render after
-- the answer, rather than being lost.
prop_a_replacement_lands_after_the_close_is_answered =
  withTests 1 . property $ do
    (whileWaiting, afterNo) <- evalIO $ do
      received <- newTBQueueIO 10
      let both  = markup (asking (labelTabs [("a", "First"), ("b", "Second")]))
          swapped = asking defaultTabViewParams
            { tabs =
              [ Tab "a" "First" (widget Gtk.ToggleButton [#label := ("one" :: Text)])
              , Tab "b" "Second" (widget Gtk.Label [#label := ("in Second" :: Text)])
              ]
            }
          mixed = markup swapped
          no    = markup swapped { closeAnswer = Just ("a", False) }
      (window, state, view) <- openView both
      sub <- runUI (subscribe both state (atomically . writeTBQueue received))
      closeFromButton view 0
      _             <- runUI (patch' state both mixed)
      whileWaiting' <- runUI (kindsOf view)
      _             <- runUI (patch' state mixed no)
      afterNo'      <- runUI (kindsOf view)
      runUI $ do
        cancel sub
        Gtk.windowDestroy window
      pure (whileWaiting', afterNo')
    whileWaiting === ["other", "other"]
    afterNo === ["button", "other"]

-- | Which pages hold a button, in the order the view has them.
kindsOf :: Adw.TabView -> IO [Text]
kindsOf view = do
  children <- pageChildren view
  buttons  <- traverse (Gtk.castTo Gtk.ToggleButton) children
  pure (map (maybe "other" (const "button")) buttons)

-- * The page that is showing, and the ones that are not

-- | A tab view shows one page at a time, so a patch touches the widget
-- in that page and no other. Twenty-four sheets open is then one grid
-- patched per render rather than twenty-four.
--
-- The title of a tab is set either way, because a tab shows its title
-- whether its page is up or not.
prop_a_page_that_is_not_showing_is_not_patched = withTests 1 . property $ do
  (titles, labels) <- evalIO $ renderTabs
    [ markup (labelTabs [("a", "First"), ("b", "Second")])
    , markup (labelTabs [("a", "Edited"), ("b", "Changed")])
    ]
    (\view -> (,) <$> pageTitles view <*> pageLabels view)
  titles === ["Edited", "Changed"]
  labels === ["in Edited", "in Second"]

-- | The page the markup selects is patched in the same render, because
-- the patching happens after the selecting.
prop_a_page_the_markup_selects_is_patched = withTests 1 . property $ do
  labels <- evalIO $ renderTabs
    [ markup (labelTabs [("a", "First"), ("b", "Second")])
    , markup (labelTabs [("a", "First"), ("b", "Changed")]) { selected = Just "b" }
    ]
    pageLabels
  labels === ["in First", "in Changed"]

-- | Somebody clicking a tab brings its page up to date there and then,
-- without waiting for a render. A program that does not listen for the
-- selection renders nothing in answer to it, and still shows what its
-- markup says.
prop_a_page_is_patched_when_somebody_selects_it = withTests 1 . property $ do
  (before, after) <- evalIO $ do
    let first  = markup (labelTabs [("a", "First"), ("b", "Second")])
        second = markup (labelTabs [("a", "First"), ("b", "Changed")])
    (window, state, view) <- openView first
    _       <- runUI (patch' state first second)
    before' <- runUI (pageLabels view)
    selectFromTheTab view 1
    after'  <- runUI (pageLabels view)
    runUI (Gtk.windowDestroy window)
    pure (before', after')
  before === ["in First", "in Second"]
  after === ["in First", "in Changed"]

-- | A page away for several renders is patched against the markup it
-- was last drawn from, which is none of the renders in between.
--
-- This is why a page carries that markup: the render before is the
-- wrong thing to patch against once a page has been skipped even once.
prop_a_page_away_for_renders_is_patched_against_what_drew_it =
  withTests 1 . property $ do
    labels <- evalIO $ renderTabs
      [ markup (labelTabs [("a", "First"), ("b", "Second")])
      , markup (labelTabs [("a", "First"), ("b", "Twice")])
      , markup (labelTabs [("a", "First"), ("b", "Thrice")])
      , markup (labelTabs [("a", "First"), ("b", "Fourth")])
      ]
      (\view -> do
        selectPage view 1
        pageLabels view
      )
    labels === ["in First", "in Fourth"]

-- | The handlers on a page are the ones of the render it was last
-- patched in, so a page that comes up for showing reports this
-- render's events rather than the ones it was built with.
prop_a_widget_on_a_page_that_came_back_emits_the_newest_event =
  withTests 1 . property $ do
    events <- evalIO $ do
      received <- newTBQueueIO 10
      let first  = markup (stampedTabs "" [("a", "First"), ("b", "Second")])
          second = markup (stampedTabs "-again" [("a", "First"), ("b", "Second")])
      (window, state, view) <- openView first
      sub <- runUI (subscribe first state (atomically . writeTBQueue received))
      _   <- runUI (patch' state first second)
      selectFromTheTab view 1
      runUI $ do
        children <- pageChildren view
        case children of
          (_ : second' : _) -> do
            button <- Gtk.unsafeCastTo Gtk.ToggleButton second'
            Gtk.toggleButtonSetActive button True
          _ -> fail "no pages"
      events <- atomically (flushTBQueue received)
      runUI $ do
        cancel sub
        Gtk.windowDestroy window
      pure events
    events === [Pressed "b-again"]

-- | A page whose widget has to be replaced while it is not showing is
-- replaced when it comes up, and keeps its place and its title.
prop_a_page_replaced_while_away_keeps_its_place = withTests 1 . property $ do
  (titles, kinds) <- evalIO $ do
    let labels = markup (labelTabs [("a", "First"), ("b", "Second")])
        mixed  = markup defaultTabViewParams
          { tabs =
            [ Tab "a" "First" (widget Gtk.Label [#label := ("in First" :: Text)])
            , Tab "b" "Second" (widget Gtk.ToggleButton [#label := ("two" :: Text)])
            ]
          }
    (window, state, view) <- openView labels
    _      <- runUI (patch' state labels mixed)
    selectFromTheTab view 1
    result <- runUI ((,) <$> pageTitles view <*> kindsOf view)
    runUI (Gtk.windowDestroy window)
    pure result
  titles === ["First", "Second"]
  kinds === ["other", "button"]

-- * The pages and the markup, over a run of whatever anybody does

-- | One thing somebody or some program does to a tab view.
--
-- A position is taken modulo however many tabs there are, so every
-- step applies to a view of any size and the generator below needs to
-- know nothing about the state it is generating for.
data Step
  = AddTab
  | DropTab Int
  | SwapKind Int
  | SelectTab Int
  | ClickTab Int
  | ClickClose Int
  | AnswerClose Bool
  deriving (Eq, Show)

-- | What the markup says, as the test understands it.
data Model = Model
  { modelTabs    :: [(Text, Bool)]
  -- ^ The key of each tab, and whether its widget is a button.
  , modelPending :: [Text]
  -- ^ The closes somebody has asked about and nobody has answered.
  , modelAnswer  :: Maybe (Text, Bool)
  -- ^ The answer this render carries, which is for one render only.
  , modelFresh   :: Int
  }

start :: Model
start = Model { modelTabs    = [("a", False), ("b", False)]
              , modelPending = []
              , modelAnswer  = Nothing
              , modelFresh   = 0
              }

steps :: Gen [Step]
steps = Gen.list (Range.linear 2 18) step
 where
  step = Gen.choice
    [ pure AddTab
    , DropTab <$> position
    , SwapKind <$> position
    , SelectTab <$> position
    , ClickTab <$> position
    , ClickClose <$> position
    , AnswerClose <$> Gen.bool
    ]
  -- A small range on purpose: two steps that land on the same tab are
  -- where the awkward interleavings are, and a wide range of
  -- positions is a wide range of steps that do not meet.
  position = Gen.int (Range.linear 0 2)

-- | The markup a model says, with somebody to ask about a close.
markupOf :: Model -> Widget Event
markupOf model = markup
  defaultTabViewParams
    { tabs        = Vector.fromList (map each (modelTabs model))
    , onClosePage = Just Closing
    , closeAnswer = modelAnswer model
    }
 where
  each (key, isButton) = Tab
    key
    ("title " <> key)
    (if isButton
      then widget Gtk.ToggleButton [#label := key]
      else widget Gtk.Label [#label := key]
    )

-- | Take a step: what it does to the view before the render, and what
-- the markup says afterwards.
--
-- A step that cannot apply, such as dropping a tab of a view with no
-- tabs, does nothing and says what it said.
takeStep :: Adw.TabView -> Model -> Step -> IO Model
takeStep view model = \case
  AddTab ->
    let key = "k" <> Text.pack (show (modelFresh model))
    in  pure model { modelTabs  = modelTabs model <> [(key, False)]
                   , modelFresh = modelFresh model + 1
                   , modelAnswer = Nothing
                   }
  DropTab at -> pure $ case pick model at of
    Nothing  -> clearAnswer model
    Just key -> model { modelTabs    = filter ((/= key) . fst) (modelTabs model)
                      , modelPending = filter (/= key) (modelPending model)
                      , modelAnswer  = Nothing
                      }
  SwapKind at -> pure $ case pick model at of
    Nothing  -> clearAnswer model
    Just key -> model
      { modelTabs   = [ if k == key then (k, not b) else (k, b)
                      | (k, b) <- modelTabs model
                      ]
      , modelAnswer = Nothing
      }
  SelectTab at -> pure (clearAnswer model) <* for_ (pick model at) (const (pure ()))
  ClickTab at -> do
    for_ (positionOf model at) (selectPage view)
    pure (clearAnswer model)
  ClickClose at -> case positionOf model at of
    Nothing       -> pure (clearAnswer model)
    Just position -> do
      closing <- Adw.tabViewGetNthPage view position
      Adw.tabViewClosePage view closing
      pure $ case pick model at of
        Nothing  -> clearAnswer model
        Just key -> (clearAnswer model) { modelPending = modelPending model <> [key] }
  AnswerClose said -> pure $ case modelPending model of
    []           -> clearAnswer model
    (key : rest) -> model
      { modelAnswer  = Just (key, said)
      , modelPending = rest
      , modelTabs    = if said
                         then filter ((/= key) . fst) (modelTabs model)
                         else modelTabs model
      }
 where
  clearAnswer m = m { modelAnswer = Nothing }

pick :: Model -> Int -> Maybe Text
pick model at = fst <$> at' where
  at' | null (modelTabs model) = Nothing
      | otherwise = Just (modelTabs model !! (at `mod` length (modelTabs model)))

positionOf :: Model -> Int -> Maybe Int32
positionOf model at
  | null (modelTabs model) = Nothing
  | otherwise              = Just (fromIntegral (at `mod` length (modelTabs model)))

-- | The pages of the view are the tabs of the markup, in that order,
-- after every render of a run of whatever anybody does.
--
-- This is the rule nothing but a comment held. A page the markup no
-- longer names, or a second page for a key that has one, is a tab
-- nobody can patch and whose close button answers a question nobody
-- asked. One arrived through a widget replaced while a close was
-- waiting, and the only reason it was found is that Cellar saw the
-- criticals it caused.
prop_the_pages_are_the_tabs_whatever_happens = withTests 100 . property $ do
  plan <- forAll steps
  titles <- evalIO $ do
    (window, state, view) <- openView (markupOf start)
    let step (model, old) next = do
          model' <- runUI (takeStep view model next)
          let new = markupOf model'
          patched <- runUI (patch' state old new)
          seen    <- runUI (pageTitles view)
          pure ((model', new), (map fst (modelTabs model'), seen, patched))
    (_, seen) <- foldM
      (\(carried, acc) next -> do
        (carried', answer) <- step carried next
        pure (carried', acc <> [answer])
      )
      ((start, markupOf start), [])
      plan
    runUI (Gtk.windowDestroy window)
    pure [ (map ("title " <>) keys, pages) | (keys, pages, _) <- seen ]
  for_ titles $ \(wanted, seen) -> seen === wanted

tests :: IO Bool
tests = checkParallel $$(discover)
