{-# OPTIONS_GHC -Wno-simplifiable-class-constraints #-}

-- | A declarative @AdwTabView@.
--
-- A tab view holds pages, and a page holds a widget and a title. Each
-- tab carries a key of your own choosing, which is how one render is
-- matched with the next:
--
-- @
-- tabView []
--   defaultTabViewParams
--     { tabs       = [ Tab "first" "First" (widget Gtk.Label [])
--                    , Tab "second" "Second" (widget Gtk.Label [])
--                    ]
--     , selected   = Just "first"
--     , onSelected = Just Chose
--     }
-- @
--
-- A tab that keeps its key keeps its page. A key that is new is
-- appended, a key that is gone is closed, and the pages are put in the
-- order the vector is in.
--
-- == The page that is showing
--
-- A tab view shows one page at a time, and a patch touches the widget
-- in that page alone. Twenty-four sheets open is one grid patched per
-- render rather than twenty-four, and the markup of the others is
-- never built, because it is a thunk nobody forces.
--
-- A page is brought up to date as it comes up for showing: the markup
-- selecting it does that, and so does somebody clicking its tab, there
-- and then rather than at the next render. A program that does not
-- watch 'onSelected' therefore still shows what its markup says.
--
-- A page is patched against the markup it was last patched against,
-- which it carries. That is not the render before, for a page the
-- renders skipped, and the ones in between need no replaying: a patch
-- is a difference between two markups rather than a list of steps.
--
-- Two things follow. A tab's title is set on every render whether its
-- page is showing or not, because a tab shows its title either way.
-- And the widget in a page keeps its handlers between renders, the way
-- a row of a model view does, so they are the handlers of the render
-- the page was last patched in. They are made again as the page comes
-- up, before anybody can reach the widgets they sit on.
--
-- The view is the tabs and nothing else: an @AdwTabBar@ or an
-- @AdwTabOverview@ is a widget of its own, pointed at this one with
-- @view@, for which "GI.Gtk.Declarative.References" has 'reference'.
--
-- == Closing a tab
--
-- When somebody clicks the close button on a tab, a program usually
-- wants to ask something before the tab goes: whether to save it, say.
-- So a close from the tab's own button is a question rather than an
-- act. The view emits 'onClosePage' with the key and holds the page
-- open. The answer comes back in a later render, in 'closeAnswer', and
-- the page closes then, or stays.
--
-- A view with no 'onClosePage' has nobody to ask, so a close from the
-- button does nothing at all. Taking the tab out of 'tabs' is what
-- closes it, and that never asks.
--
-- Everything about a page with a close waiting on it waits for the
-- answer. A second click on its tab's button is not a second question.
-- A widget of another kind in the markup, which is a page that has to
-- be made again, is made after the answer rather than before it: a
-- page with a close waiting cannot be closed, which is what waiting
-- means, so replacing it then would leave the old page in the view
-- beside the new one.
module GI.Gtk.Declarative.Adwaita.TabView
  ( TabView
  , Tab(..)
  , TabViewParams(..)
  , defaultTabViewParams
  , tabView
  )
where

import           Control.Exception              ( finally )
import           Control.Monad                  ( unless
                                                , when
                                                )
import           Data.Foldable                  ( for_ )
import           Data.Int                       ( Int32 )
import           Data.IORef
import           Data.Maybe                     ( isNothing )
import           Data.Text                      ( Text )
import           Data.Typeable
import           Data.Vector                    ( Vector )
import qualified Data.Vector                   as Vector
import qualified GI.Adw                        as Adw
import qualified GI.Gtk                        as Gtk

import           GI.Gtk.Declarative.Attributes
import           GI.Gtk.Declarative.Attributes.Collected
import           GI.Gtk.Declarative.Attributes.Internal
import           GI.Gtk.Declarative.EventSource
import           GI.Gtk.Declarative.Patch
import           GI.Gtk.Declarative.State
import           GI.Gtk.Declarative.Widget

-- | One tab of a tab view.
data Tab event = Tab
  { tabKey   :: Text
  -- ^ Tells this tab from the others across a render. A tab that keeps
  -- its key keeps its page and the state of the widget in it.
  , tabTitle :: Text
  , tabChild :: Widget event
  }
  deriving (Functor)

-- | The tabs of a view, and what to do about them.
data TabViewParams event = TabViewParams
  { tabs        :: Vector (Tab event)
  , selected    :: Maybe Text
  -- ^ Select the tab with this key, when the value differs from the
  -- one before. A command rather than a property: it says what to do
  -- now, not what must hold.
  , onSelected  :: Maybe (Text -> event)
  -- ^ Emitted when somebody else selects a tab. A selection this
  -- markup asked for does not emit.
  , onReordered :: Maybe (Vector Text -> event)
  -- ^ Emitted with all the keys, in their new order, when somebody
  -- drags a tab somewhere else.
  , onClosePage :: Maybe (Text -> event)
  -- ^ Emitted when somebody clicks a tab's close button. The tab stays
  -- until 'closeAnswer' says what to do with it.
  , closeAnswer :: Maybe (Text, Bool)
  -- ^ The answer to the last 'onClosePage': the key that was asked
  -- about, and whether the tab goes. Acted on once, when it arrives.
  }
  deriving (Functor)

-- | A tab view with no tabs, which emits nothing.
defaultTabViewParams :: TabViewParams event
defaultTabViewParams = TabViewParams { tabs        = mempty
                                     , selected    = Nothing
                                     , onSelected  = Nothing
                                     , onReordered = Nothing
                                     , onClosePage = Nothing
                                     , closeAnswer = Nothing
                                     }

-- | A declarative tab view. As with the model views, the events the
-- markup emits and the events the view is read as are two types with a
-- function between them, so that 'fmap' leaves the state alone.
data TabView event where
  TabView
    ::Typeable inner
    => Vector (Attribute Adw.TabView inner)
    -> TabViewParams inner
    -> (inner -> event)
    -> TabView event

instance Functor TabView where
  fmap f (TabView attributes params toEvent) =
    TabView attributes params (f . toEvent)

-- | A tab view is a widget of its own rather than a widget over
-- something else, so it says how it converts to a 'Widget' itself. The
-- instance in the core package is for the widgets that take a type
-- parameter, such as the model views over their items.
instance FromWidget TabView Widget where
  fromWidget = Widget

-- | Construct a tab view from attributes and parameters.
tabView
  :: (Typeable event, FromWidget TabView target)
  => Vector (Attribute Adw.TabView event)
  -> TabViewParams event
  -> target event
tabView attributes params = fromWidget (TabView attributes params id)

--
-- What the view keeps between renders
--

-- | Markup from some render, with the event type it was read as
-- hidden.
--
-- A page that is not showing is not patched, so the markup its widget
-- was last patched against is not this render's and not the render
-- before's either. It is kept here instead, and a page that comes up
-- for showing is patched against it however many renders ago it was.
data Drawn where
  Drawn ::Widget drawn -> Drawn

-- | One tab as it stands: the page GTK holds, the state of the widget
-- in it, and what that widget was last drawn from.
data TabRecord = TabRecord
  { recordKey     :: Text
  , recordPage    :: Adw.TabPage
  , recordState   :: SomeState
  , recordDrawn   :: Drawn
  -- ^ The markup the widget in this page was last patched against.
  , recordCurrent :: Bool
  -- ^ Whether that markup is the one this render asked for. False for
  -- a page that was not showing when the render happened.
  , recordCancel  :: IO ()
  -- ^ Disconnects the handlers of the widget in this page. A page
  -- keeps its handlers between renders, the way a row of a model view
  -- does.
  }

-- | The handlers of the render that is showing. Kept in a reference,
-- because the signals are connected once and the handlers arrive
-- again with every render.
data Handlers event = Handlers
  { handleSelected  :: Maybe (Text -> event)
  , handleReordered :: Maybe (Vector Text -> event)
  , handleClosePage :: Maybe (Text -> event)
  }

handlersOf :: TabViewParams event -> Handlers event
handlersOf params = Handlers { handleSelected  = onSelected params
                             , handleReordered = onReordered params
                             , handleClosePage = onClosePage params
                             }

data TabViewState event = TabViewState
  { stateRecords  :: IORef (Vector TabRecord)
  -- ^ The tabs in the view, in the order they are in.
  , stateSink     :: IORef (event -> IO ())
  , stateHandlers :: IORef (Handlers event)
  , statePending  :: IORef (Vector (Text, Adw.TabPage))
  -- ^ The closes somebody asked for, waiting for an answer. More than
  -- one at a time, because nothing stops a person clicking the close
  -- button on a second tab while the first is still being asked
  -- about.
  , stateQuiet    :: IORef Bool
  -- ^ True while this library is the one changing the view. GTK tells
  -- a tab view about every change, its own included, and a render is
  -- not news to the program that asked for it.
  , stateSelected :: IORef (Maybe Text)
  -- ^ The last selection this markup asked for.
  , stateTabs     :: IORef (Vector (Tab event))
  -- ^ The tabs of the newest render, for the moments that are not a
  -- render: somebody selecting a tab brings its page up to date there
  -- and then, and this is the markup it is brought up to.
  }

newTabViewState :: TabViewParams event -> IO (TabViewState event)
newTabViewState params =
  TabViewState
    <$> newIORef mempty
    <*> newIORef noSink
    <*> newIORef (handlersOf params)
    <*> newIORef mempty
    <*> newIORef False
    <*> newIORef Nothing
    <*> newIORef (tabs params)

noSink :: event -> IO ()
noSink _ = pure ()

-- | Whether somebody is being asked about closing this tab.
askedAbout :: TabViewState event -> Text -> IO Bool
askedAbout state key = do
  pending <- readIORef (statePending state)
  pure (Vector.elem key (fmap fst pending))

-- | Do something to the view without hearing about it afterwards.
quietly :: TabViewState event -> IO a -> IO a
quietly state action = do
  writeIORef (stateQuiet state) True
  action `finally` writeIORef (stateQuiet state) False

emit :: TabViewState event -> Maybe event -> IO ()
emit state event = for_ event $ \e -> do
  sink <- readIORef (stateSink state)
  sink e

--
-- Patchable
--

instance Patchable TabView where
  create (TabView attributes params _toEvent) = do
    let collected = collectAttributes attributes
    view  <- Gtk.new Adw.TabView (constructProperties collected)
    updateClasses view mempty (collectedClasses collected)
    slots <- createSlots view attributes
    resolveReferences view attributes

    state <- newTabViewState params
    connectSignals view state
    quietly state $ do
      applyTabs view state (tabs params)
      applySelection view state (selected params)
    runAfterCreated view attributes

    pure
      (SomeState (StateTreeWidget (StateTreeNode view collected state slots)))

  patch (SomeState (st :: StateTree stateType w1 c1 e1 cs)) (TabView oldAttributes _oldParams _) new@(TabView (newAttributes :: Vector (Attribute Adw.TabView inner)) newParams _)
    = case (st, eqT @w1 @Adw.TabView, eqT @cs @(TabViewState inner)) of
      (StateTreeWidget top, Just Refl, Just Refl) ->
        let oldCollected      = stateTreeCollectedAttributes top
            newCollected      = collectAttributes newAttributes
            oldCollectedProps = collectedProperties oldCollected
            newCollectedProps = collectedProperties newCollected
        in  if oldCollected `canBeModifiedTo` newCollected
              then Modify $ do
                let view  = stateTreeWidget top
                    state = stateTreeCustomState top
                updateProperties view oldCollectedProps newCollectedProps
                updateOtherProperties view oldCollected newCollected
                updateClasses view
                              (collectedClasses oldCollected)
                              (collectedClasses newCollected)
                slots <- patchSlots view
                                    (stateTreeSlots top)
                                    oldAttributes
                                    newAttributes
                resolveReferences view newAttributes

                writeIORef (stateHandlers state) (handlersOf newParams)
                writeIORef (stateTabs state)     (tabs newParams)
                quietly state $ do
                  answerPending view state newParams
                  applyTabs view state (tabs newParams)
                  applySelection view state (selected newParams)
                  -- Last, because the page that is showing is the one
                  -- the two calls above have settled on.
                  patchShowing view state (tabs newParams)

                pure
                  (SomeState
                    (StateTreeWidget top
                      { stateTreeCollectedAttributes = newCollected
                      , stateTreeSlots               = slots
                      }
                    )
                  )
              else Replace (create new)
      _ -> Replace (create new)

--
-- EventSource
--

instance EventSource TabView where
  subscribe (TabView (attributes :: Vector (Attribute Adw.TabView inner)) _params toEvent) (SomeState (st :: StateTree stateType w c e cs)) cb
    = case (st, eqT @cs @(TabViewState inner)) of
      (StateTreeWidget top, Just Refl) -> do
        let state = stateTreeCustomState top
            sink  = cb . toEvent
        writeIORef (stateSink state) sink
        view      <- Gtk.unsafeCastTo Adw.TabView (stateTreeWidget top)
        handlers' <- addSignalHandlers sink view attributes
        slots     <- subscribeSlots (stateTreeSlots top) attributes sink
        -- The widget in a page keeps its handlers between renders, and
        -- reports through this sink, so there is nothing to subscribe
        -- to here. What the cancellation below does is close the sink:
        -- a page goes on holding its handlers and they report
        -- nowhere, which is what the model views do with their rows.
        pure
          (  handlers'
          <> slots
          <> fromCancellation (writeIORef (stateSink state) noSink)
          )
      _ -> pure mempty

--
-- The signals
--

connectSignals :: Adw.TabView -> TabViewState event -> IO ()
connectSignals view state = do
  _ <- Adw.onTabViewClosePage view (closeRequested view state)
  _ <- Adw.onTabViewPageReordered view $ \_page _position ->
    unlessQuiet state $ do
      handlers <- readIORef (stateHandlers state)
      for_ (handleReordered handlers) $ \make -> do
        keys <- currentKeys view state
        emit state (Just (make keys))
  _ <- Gtk.on view (Gtk.PropertyNotify #selectedPage) $ \_pspec ->
    unlessQuiet state $ do
      -- Somebody has chosen a page this library did not choose, and
      -- the page they chose may be behind: the patch that skipped it
      -- is why this widget is quick. So it is brought up to the newest
      -- markup here, before anything is reported, and a program that
      -- does not listen for a selection still shows what it says.
      wanted <- readIORef (stateTabs state)
      quietly state (patchShowing view state wanted)
      handlers <- readIORef (stateHandlers state)
      for_ (handleSelected handlers) $ \make -> do
        page    <- Adw.tabViewGetSelectedPage view
        records <- readIORef (stateRecords state)
        for_ page $ \page' ->
          for_ (Vector.find ((== page') . recordPage) records)
            $ \record -> emit state (Just (make (recordKey record)))
  pure ()

unlessQuiet :: TabViewState event -> IO () -> IO ()
unlessQuiet state action = do
  quiet <- readIORef (stateQuiet state)
  unless quiet action

-- | Somebody clicked a tab's close button.
--
-- Returning 'True' stops the default, which is what holds the page
-- open until the program says what to do with it. A view with nobody
-- to ask holds nothing open: it finishes the close with a no, which
-- leaves the page as it was and the button usable again.
closeRequested
  :: Adw.TabView -> TabViewState event -> Adw.TabPage -> IO Bool
closeRequested view state page = do
  quiet <- readIORef (stateQuiet state)
  if quiet
    then pure False
    else do
      records  <- readIORef (stateRecords state)
      handlers <- readIORef (stateHandlers state)
      let asked = Vector.find ((== page) . recordPage) records
      case (asked, handleClosePage handlers) of
        (Just record, Just make) -> do
          modifyIORef' (statePending state)
                       (`Vector.snoc` (recordKey record, page))
          emit state (Just (make (recordKey record)))
          pure True
        -- Nobody to ask, so nothing is held open: the close is
        -- finished with a no, which leaves the page as it was and the
        -- button usable again.
        (Just _, Nothing) -> do
          Adw.tabViewClosePageFinish view page False
          pure True
        -- A page this view holds no record of. Finishing a close on it
        -- would be answering a question nobody asked, so it is let go
        -- instead: the default closes it, and the view is rid of a page
        -- that nothing here names.
        (Nothing, _) -> pure False

-- | The keys of the pages in the view, in the order the view has them.
currentKeys :: Adw.TabView -> TabViewState event -> IO (Vector Text)
currentKeys view state = do
  records <- readIORef (stateRecords state)
  count   <- Adw.tabViewGetNPages view
  keys    <- traverse (keyOf records) (Vector.enumFromTo 0 (count - 1))
  pure (Vector.concatMap id keys)
 where
  keyOf records index = do
    page <- Adw.tabViewGetNthPage view index
    pure $ case Vector.find ((== page) . recordPage) records of
      Just record -> Vector.singleton (recordKey record)
      Nothing     -> mempty

--
-- The tabs
--

-- | Finish a close somebody asked for, once this render says what to
-- do with it.
--
-- The answer is 'closeAnswer', or the tab being gone from the markup,
-- which says the same thing. A close nothing answers stays open, and
-- is asked about again the next time somebody clicks the button.
answerPending
  :: Adw.TabView -> TabViewState event -> TabViewParams event -> IO ()
answerPending view state params = do
  pending <- readIORef (statePending state)
  writeIORef (statePending state) (Vector.filter (isNothing . answer) pending)
  for_ pending $ \asked@(key, page) -> for_ (answer asked) $ \said -> do
    Adw.tabViewClosePageFinish view page said
    when said $ do
      records <- readIORef (stateRecords state)
      for_ (Vector.find ((== key) . recordKey) records) recordCancel
      writeIORef (stateRecords state)
                 (Vector.filter ((/= key) . recordKey) records)
 where
  wanted key = Vector.elem key (fmap tabKey (tabs params))
  answer (key, _) = case closeAnswer params of
    Just (about, said) | about == key -> Just said
    _ | not (wanted key)              -> Just True
    _                                 -> Nothing

-- | Bring the pages in line with the tabs asked for.
--
-- A tab that keeps its key keeps its page, a key that is new is
-- appended, and a key that is gone is closed without asking anybody,
-- because the markup has already said so. The pages end up in the
-- order the vector is in.
--
-- The widget inside a page that was already there is not patched here.
-- 'patchShowing' does that, for the one page that is showing.
applyTabs
  :: Adw.TabView -> TabViewState event -> Vector (Tab event) -> IO ()
applyTabs view state wanted = do
  records <- readIORef (stateRecords state)
  let wantedKeys = fmap tabKey wanted
      isWanted r = Vector.elem (recordKey r) wantedKeys
  for_ (Vector.filter (not . isWanted) records) (dropPage view)
  let kept = Vector.filter isWanted records
  made <- traverse (place kept) wanted
  writeIORef (stateRecords state) made
  -- The pages are in the order they were made in, which is the order
  -- the vector had before this render. Putting them in the order asked
  -- for is a move each, and a move of a page that is already there
  -- costs nothing.
  Vector.imapM_ (\index record -> reorder index (recordPage record)) made
 where
  reorder index page =
    () <$ Adw.tabViewReorderPage view page (fromIntegral index :: Int32)

  place kept tab = case Vector.find ((== tabKey tab) . recordKey) kept of
    Nothing     -> newTab view state (tabKey tab) (tabTitle tab) (tabChild tab)
    -- A title is read off the tab rather than the page, so every tab
    -- has one set whether it is showing or not.
    Just record -> do
      Adw.tabPageSetTitle (recordPage record) (tabTitle tab)
      pure record { recordCurrent = False }

-- | Patch the widget in the page that is showing, and in no other.
--
-- A tab view shows one page at a time, and a page that is not showing
-- cannot change anything a person can see until it is. So the markup
-- of the others is left alone, which costs nothing rather than costing
-- less: `tabChild` is a thunk, and markup that is never patched is
-- never built.
--
-- The page is patched against the markup it was last patched against,
-- out of its own record, which is not the render before for a page
-- that has been away for a few of them.
patchShowing
  :: Adw.TabView -> TabViewState event -> Vector (Tab event) -> IO ()
patchShowing view state wanted = do
  showing <- Adw.tabViewGetSelectedPage view
  for_ showing $ \page -> do
    records <- readIORef (stateRecords state)
    for_ (Vector.findIndex ((== page) . recordPage) records) $ \index -> do
      let record = records Vector.! index
      unless (recordCurrent record)
        $ for_ (Vector.find ((== recordKey record) . tabKey) wanted)
        $ \tab -> do
            record' <- patchPage view state index record tab
            modifyIORef' (stateRecords state)
                         (\current -> current Vector.// [(index, record')])

-- | Bring one page up to the markup given, and connect the handlers of
-- what comes out.
patchPage
  :: Adw.TabView
  -> TabViewState event
  -> Int
  -> TabRecord
  -> Tab event
  -> IO TabRecord
patchPage view state index record tab = case recordDrawn record of
  Drawn before -> case patch (recordState record) before (tabChild tab) of
    Keep     -> do
      recordCancel record
      drawn (recordState record) (recordPage record)
    Modify f -> do
      recordCancel record
      state' <- f
      drawn state' (recordPage record)
    -- A page holds the widget it was made with, so a widget that has
    -- to be replaced is a page that has to be made again. It takes the
    -- place of the one it replaces, and the showing of it.
    Replace f -> do
      waiting <- askedAbout state (recordKey record)
      if waiting
        -- Unless somebody is being asked whether this page can close.
        -- A page with a close waiting on it cannot be closed: that is
        -- what waiting means, and adw_tab_view_close_page does nothing
        -- at all for such a page. Replacing it would leave the old page
        -- in the view beside the new one, with nothing naming it. So
        -- the replacement waits for the answer, the way everything else
        -- about this page does, and the render after the answer makes
        -- it. The record is left as it stands, handlers and all.
        then pure record
        else do
          recordCancel record
          closePage view (recordPage record)
          made <- f
          page <- Adw.tabViewAppend view =<< someStateWidget made
          Adw.tabPageSetTitle page (tabTitle tab)
          _    <- Adw.tabViewReorderPage view page (fromIntegral index :: Int32)
          Adw.tabViewSetSelectedPage view page
          drawn made page
 where
  drawn state' page = do
    cancel' <- subscribePage state (tabChild tab) state'
    pure record { recordPage    = page
                , recordState   = state'
                , recordDrawn   = Drawn (tabChild tab)
                , recordCurrent = True
                , recordCancel  = cancel'
                }

-- | A page holding a widget of its own.
newTab
  :: Adw.TabView
  -> TabViewState event
  -> Text
  -> Text
  -> Widget event
  -> IO TabRecord
newTab view state key title child = do
  made    <- create child
  page    <- Adw.tabViewAppend view =<< someStateWidget made
  Adw.tabPageSetTitle page title
  cancel' <- subscribePage state child made
  pure TabRecord { recordKey     = key
                 , recordPage    = page
                 , recordState   = made
                 , recordDrawn   = Drawn child
                 , recordCurrent = True
                 , recordCancel  = cancel'
                 }

-- | Connect the handlers of the widget in a page.
--
-- A page keeps its handlers between renders, the way a row of a model
-- view does, and they report through the view's own sink: a reference
-- that holds a no-op until somebody subscribes to the view, and holds
-- one again when they cancel. So a page that is brought up to date in
-- a callback of GTK's is live from that moment rather than from the
-- next render.
--
-- A page that is not showing keeps the handlers of the render it was
-- last patched in. They are a render or more old, which is sound while
-- nobody can reach the widget they are on, and they are made again
-- when the page comes up for showing.
subscribePage
  :: TabViewState event -> Widget event -> SomeState -> IO (IO ())
subscribePage state child drawn = do
  subscription <- subscribe
    child
    drawn
    (\event -> readIORef (stateSink state) >>= ($ event))
  pure (cancel subscription)

-- | Take a page away: its handlers first, then the page.
dropPage :: Adw.TabView -> TabRecord -> IO ()
dropPage view record = do
  recordCancel record
  closePage view (recordPage record)

-- | Take a page away. This runs while the view is quiet, so the close
-- goes through rather than being asked about.
closePage :: Adw.TabView -> Adw.TabPage -> IO ()
closePage = Adw.tabViewClosePage

-- | Select the tab this render asks for, if it asks for a different
-- one than the render before.
applySelection :: Adw.TabView -> TabViewState event -> Maybe Text -> IO ()
applySelection view state chosen = do
  previous <- readIORef (stateSelected state)
  when (chosen /= previous) $ for_ chosen $ \key -> do
    records <- readIORef (stateRecords state)
    for_ (Vector.find ((== key) . recordKey) records)
      $ \record -> Adw.tabViewSetSelectedPage view (recordPage record)
  writeIORef (stateSelected state) chosen
